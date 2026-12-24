/* A stand-in for the llama.cpp library, to test src/backend_llama.c without
 * it. The structs are copied by hand from llama.h of release b13604, so the
 * real calling convention is exercised; everything behind them is a toy.
 *
 * The toy language: bytes are tokens 0-255 and 256 is the end mark. The next
 * token is the byte after the last one, and after 'z' the text ends.
 *
 * An adapter is one number, added to the score of the token that was last. The
 * higher it is the more the toy repeats itself.
 *
 * FAKE_OLDER moves the fields a client depends on, as another release might;
 * FAKE_MISSING leaves a function out. FAKE_TRAIN can also train an adapter:
 * a step raises that number by 1000 times the rate for a text that only
 * repeats itself, and by nothing for one that never does. It breaks on a text
 * that starts with 'X', and stops the program on one that starts with 'C'.
 * Of a text with masks only the tokens that are to be learned count. An
 * adapter whose file name has "halfway" in it is begun and then fails.
 *
 * The toy conversation: <user>text<end> and a new line, and <end> is the end
 * mark if the text is read as format. A letter in the model file asks for a
 * format that is 'n' none, 'u' unknown, 'e' without the end mark, 's' without
 * the system's part, 'd' different once the answer is there, 'r' with the last
 * turn first.
 *
 * $FAKE_WAIT_MS makes everything take that long. */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#endif
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <windows.h>
#define API __declspec(dllexport)
#else
#include <time.h>
#define API __attribute__((visibility("default")))
#endif

struct llama_model_params {
#if defined(FAKE_OLDER)
    int32_t n_gpu_layers;
#endif
    void **devices;
    const void *tensor_buft_overrides;
#if !defined(FAKE_OLDER)
    int32_t n_gpu_layers;
#endif
    int split_mode, load_mode, lazy_mode;
    int32_t main_gpu;
    const float *tensor_split;
    bool (*progress_callback)(float, void *);
    void *progress_callback_user_data;
    const void *kv_overrides;
    bool vocab_only, check_tensors, use_extra_bufts, no_host, no_alloc, load_mtp;
#if defined(FAKE_TRAIN)
    bool training;
#endif
};

struct llama_context_params {
    uint32_t n_ctx, n_batch, n_ubatch, n_seq_max, n_rs_seq, n_outputs_max, n_outputs_max_per_seq;
    int32_t n_threads, n_threads_batch;
    int ctx_type, rope_scaling_type, pooling_type, attention_type, flash_attn_type;
    float rope_freq_base, rope_freq_scale, yarn_ext_factor, yarn_attn_factor, yarn_beta_fast, yarn_beta_slow;
    uint32_t yarn_orig_ctx;
    void *cb_eval, *cb_eval_user_data;
    int type_k, type_v;
    size_t moe_cache_size;
    float moe_cache_cpu_share;
    const char *kv_offload_dir;
    void *abort_callback, *abort_callback_data;
    bool embeddings, offload_kqv, no_perf, op_offload, swa_full, kv_unified;
    void *samplers;
    size_t n_samplers;
    void *ctx_other;
};

struct llama_batch {
    int32_t n_tokens;
    int32_t *token;
    float *embd;
    int32_t *pos, *n_seq_id, **seq_id;
    int8_t *logits;
};

struct adapter {
    struct llama_model *model;
    float strength;
    struct adapter *next;
};
struct llama_model {
    int on_gpu, plain; /* plain = weights as they are in the file */
    int broken, wide, contexts, live;
    int words; /* loaded for its vocabulary alone: nothing can be run with it */
    char format;
    unsigned seen; /* small steps done so far, a bit each */
    struct adapter *adapters;
};
struct llama_context {
    struct llama_model *model;
    uint32_t n_ctx, used;
    int32_t threads, really, last; /* the real one starts with 4 threads and only heeds the setting when it decodes */
    float logits[257];
    int to_train, flash; /* what it was made for */
    struct adapter *adapter;
    float *all; /* 257 for each token of the last batch, if they were asked for */
    int32_t n_all;
    void *trainer;
};

static void (*g_log)(int, const char *, void *);
static int g_loaded, g_started;
static int g_devs[2]; /* only their addresses matter */

static void take_time(void)
{
    const char *ms = getenv("FAKE_WAIT_MS");
    if (!ms) return;
#if defined(_WIN32)
    Sleep((DWORD)atoi(ms));
#else
    struct timespec t = {atoi(ms) / 1000, atoi(ms) % 1000 * 1000000L};
    nanosleep(&t, NULL);
#endif
}

/* as abort() ends a program, without the message box of some builds */
static void stop_all(void)
{
#if defined(_WIN32)
    TerminateProcess(GetCurrentProcess(), 3);
#endif
    abort();
}

/* like the real one, takes UTF-8 */
static FILE *open_file(const char *path, const char *mode)
{
#if defined(_WIN32)
    WCHAR w[600], m[4] = {(WCHAR)mode[0], (WCHAR)mode[1]};
    return MultiByteToWideChar(CP_UTF8, 0, path, -1, w, 600) ? _wfopen(w, m) : NULL;
#else
    return fopen(path, mode);
#endif
}

API void llama_backend_init(void) { g_started = 1; }
API void llama_log_set(void (*cb)(int, const char *, void *), void *user)
{
    (void)user;
    g_log = cb;
}
API void ggml_backend_load_all_from_path(const char *dir) { g_loaded = dir && dir[0]; }
API size_t ggml_backend_dev_count(void) { return 2; }
API void *ggml_backend_dev_get(size_t i) { return &g_devs[i]; }
API const char *ggml_backend_dev_name(void *dev) { return dev == &g_devs[1] ? "FakeGPU0" : "CPU"; }

API struct llama_model_params llama_model_default_params(void)
{
    struct llama_model_params p;
    memset(&p, 0, sizeof(p));
    p.n_gpu_layers = -1;
    p.split_mode = 1;
    p.use_extra_bufts = true;
    return p;
}

API struct llama_context_params llama_context_default_params(void)
{
    struct llama_context_params p;
    memset(&p, 0, sizeof(p));
    p.n_ctx = 512;
    p.n_batch = 2048;
    p.n_ubatch = 512;
    p.n_seq_max = 1;
    p.n_outputs_max_per_seq = 1;
    p.n_threads = p.n_threads_batch = 4;
    p.rope_scaling_type = p.pooling_type = p.attention_type = p.flash_attn_type = -1;
    p.yarn_ext_factor = -1.0f;
    p.type_k = p.type_v = 1;
    p.offload_kqv = p.no_perf = p.op_offload = p.swa_full = true;
    p.n_samplers = 0;
    return p;
}

static void complain(const char *what)
{
    if (!g_log) return;
    g_log(2, "loading\n", NULL);
    g_log(4, "fake: ", NULL);
    g_log(5, what, NULL);
    g_log(5, "\n", NULL);
    g_log(2, "done\n", NULL);
}

API struct llama_model *llama_model_load_from_file(const char *path, struct llama_model_params p)
{
    char magic[8] = {0};
    FILE *f = open_file(path, "rb");
    size_t n = f ? fread(magic, 1, 8, f) : 0;
    if (f) fclose(f);
    if (!g_started || !g_loaded) return complain("no backends are loaded"), NULL;
    if (n < 4 || memcmp(magic, "GGUF", 4) != 0) return complain("not a GGUF file"), NULL;
    /* the far end of the struct has to have arrived too */
    if (p.n_gpu_layers != -1 || p.split_mode != 1 || p.check_tensors || p.no_host || p.load_mtp || p.kv_overrides)
        return complain("settings were damaged on the way"), NULL;
    if (!p.devices) return complain("no device list"), NULL;
    /* a model too large for this computer: only its vocabulary can be had */
    if (magic[4] == 'v' && !p.vocab_only) return complain("no memory for the weights"), NULL;
    struct llama_model *m = calloc(1, sizeof(*m));
    if (m) m->plain = !p.use_extra_bufts, m->words = p.vocab_only;
    if (m) m->on_gpu = p.devices[0] == &g_devs[1], m->broken = magic[4] == 'x', m->wide = magic[4] == 'w', m->format = magic[4];
    return m;
}
API void llama_model_free(struct llama_model *m)
{
    if (m && m->live) fprintf(stderr, "fake: a model was freed while it was in use\n"), stop_all();
    for (struct adapter *a = m ? m->adapters : NULL, *next; a; a = next) next = a->next, free(a);
    free(m);
}

#if !defined(FAKE_OLDER)
static struct adapter *new_adapter(struct llama_model *m, float strength)
{
    struct adapter *a = calloc(1, sizeof(*a));
    if (a) a->model = m, a->strength = strength, a->next = m->adapters, m->adapters = a;
    return a;
}
API struct adapter *llama_adapter_lora_init(struct llama_model *m, const char *path)
{
    char magic[8] = {0};
    float strength = 0;
    FILE *f = open_file(path, "rb");
    int ok = f && fread(magic, 1, 8, f) == 8 && memcmp(magic, "GGUFlora", 8) == 0 && fread(&strength, sizeof(strength), 1, f) == 1;
    if (f) fclose(f);
    return ok ? new_adapter(m, strength) : (complain("not an adapter"), NULL);
}
API int32_t llama_set_adapters_lora(struct llama_context *c, struct adapter **a, size_t n, float *scales)
{
    if (n != 1 || scales[0] != 1.0f || a[0]->model != c->model) return -1;
    c->adapter = a[0];
    return 0;
}
#endif

API struct llama_context *llama_init_from_model(struct llama_model *m, struct llama_context_params p)
{
    int train = m->plain && p.n_ctx % 256 == 0 && p.n_batch == p.n_ctx && p.n_ubatch == p.n_ctx;
    if (m->words) return NULL;
    if (p.n_ctx == 512 && !train) return NULL;
    if ((!train && (p.n_batch != 2048 || p.n_ubatch != 128 || p.flash_attn_type != -1)) || p.yarn_ext_factor != -1.0f || !p.swa_full || p.kv_unified ||
        p.type_v != 1 || p.ctx_other)
        return NULL;
    struct llama_context *c = calloc(1, sizeof(*c));
    if (c) c->model = m, c->n_ctx = p.n_ctx, m->contexts++, m->live++, c->to_train = train, c->flash = p.flash_attn_type;
    return c;
}
API void llama_free(struct llama_context *c)
{
    if (c) c->model->live--, free(c->all), free(c->trainer);
    free(c);
}
API void llama_set_n_threads(struct llama_context *c, int32_t n, int32_t n_batch) { c->threads = n < n_batch ? n : n_batch; }

static void scores(const struct llama_context *c, int32_t last, float *out)
{
    for (int i = 0; i < 257; i++) out[i] = -1.0f - (float)i;
    out[last == 'z' || last == 256 ? 256 : (last + 1) & 255] = c->model->on_gpu ? 9.0f : 5.0f;
    if (c->adapter) out[last] += c->adapter->strength;
}

API int32_t llama_decode(struct llama_context *c, struct llama_batch b)
{
    take_time();
    c->really = c->threads;
    if (b.n_tokens < 1 || b.n_tokens > 2048 || b.embd || c->threads < 1) return -1;
    if (b.logits) { /* the scores after every token */
        if (!b.pos || !b.n_seq_id || !b.seq_id) return -1;
        for (int32_t i = 0; i < b.n_tokens; i++)
            if (b.pos[i] != (int32_t)c->used + i || b.n_seq_id[i] != 1 || b.seq_id[i][0] != 0 || !b.logits[i]) return -1;
        free(c->all);
        c->all = malloc((size_t)b.n_tokens * 257 * sizeof(float));
        c->n_all = b.n_tokens;
        for (int32_t i = 0; c->all && i < b.n_tokens; i++) scores(c, b.token[i], c->all + 257 * i);
    } else if (b.pos || b.n_seq_id || b.seq_id) return -1;
    if (c->used + (uint32_t)b.n_tokens > c->n_ctx) return 1;
    if (c->model->broken) return complain("cannot compute"), -1;
    /* where the real one would take seconds for its first small step on a
     * GPU: all of them should have been done before the first real session */
    if (c->model->on_gpu && b.n_tokens <= 8) {
        if (c->model->contexts > 1 && !(c->model->seen & (1u << b.n_tokens))) return -1;
        c->model->seen |= 1u << b.n_tokens;
    }
    c->used += (uint32_t)b.n_tokens;
    c->last = b.token[b.n_tokens - 1];
    scores(c, c->last, c->logits);
    return 0;
}
#if !defined(FAKE_MISSING)
API float *llama_get_logits_ith(struct llama_context *c, int32_t i)
{
    return i == -1 ? c->logits : i >= 0 && c->all && i < c->n_all ? c->all + 257 * i : NULL;
}
#endif

API const void *llama_model_get_vocab(const struct llama_model *m) { return m; }
API int32_t llama_vocab_n_tokens(const void *v) { return v ? 257 : 0; }
API bool llama_vocab_is_eog(const void *v, int32_t t) { return v && t == 256; }
API int32_t llama_tokenize(const void *v, const char *text, int32_t len, int32_t *out, int32_t max, bool add_special, bool parse)
{
    int32_t n = 0;
    if (!v) return -1000000;
    if (add_special && parse && n++ < max) out[0] = 1; /* a mark at the start, and only there */
    for (int32_t i = 0; i < len; i++, n++) {
        int mark = parse && len - i >= 5 && memcmp(text + i, "<end>", 5) == 0;
        if (n < max) out[n] = mark ? 256 : (unsigned char)text[i];
        i += mark ? 4 : 0;
    }
    return n > max ? -n : n;
}
struct chat_message {
    const char *role, *content;
};
API const char *llama_model_chat_template(const struct llama_model *m, const char *name)
{
    static const char *const KNOWN[] = {"e", "s", "d", "r"};
    for (int i = 0; i < 4; i++)
        if (m->format == KNOWN[i][0]) return KNOWN[i];
    return name || m->format == 'n' ? NULL : m->format == 'u' ? "?" : "toy";
}
API int32_t llama_chat_apply_template(const char *tmpl, const struct chat_message *msg, size_t n, bool add_ass, char *buf, int32_t len)
{
    size_t at = 0;
    char *all = calloc(1, 1 << 20);
    if (!all || tmpl[0] == '?') return free(all), -1;
    for (size_t k = 0; k < n; k++) {
        size_t i = tmpl[0] == 'r' ? n - 1 - k : k;
        if (tmpl[0] == 's' && strcmp(msg[i].role, "system") == 0) continue;
        at += (size_t)sprintf(all + at, "<%s>%s%s%s\n", msg[i].role, tmpl[0] == 'd' && !add_ass ? " " : "", msg[i].content, tmpl[0] == 'e' ? "" : "<end>");
    }
    if (add_ass) at += (size_t)sprintf(all + at, "<assistant>");
    if (at < (size_t)len) memcpy(buf, all, at);
    free(all);
    return (int32_t)at;
}
API int32_t llama_token_to_piece(const void *v, int32_t t, char *buf, int32_t len, int32_t lstrip, bool special)
{
    if (!v || lstrip || special || t == 256) return 0;
    if (len < 1) return -1;
    buf[0] = (char)t;
    return 1;
}
API uint64_t llama_model_size(const struct llama_model *m) { return m ? 6000000 : 0; }
API uint64_t llama_model_n_params(const struct llama_model *m) { return m ? 10000000 : 0; } /* 4.8 bits each */
API int32_t llama_model_n_layer(const struct llama_model *m) { return m ? 12 : 0; }
API int32_t llama_model_n_embd(const struct llama_model *m) { return m ? 1024 : 0; }
API int32_t llama_model_n_head(const struct llama_model *m) { return m ? 16 : 0; }
API int32_t llama_model_n_head_kv(const struct llama_model *m) { return m ? 4 : 0; }
API int32_t llama_model_n_ctx_train(const struct llama_model *m) { return m ? 5000 : 0; }
API int32_t llama_model_meta_val_str(const struct llama_model *m, const char *key, char *buf, size_t len)
{
    const char *v = strcmp(key, "general.architecture") == 0 ? "fake"
                    : !m->wide                               ? NULL
                    : strcmp(key, "fake.attention.key_length") == 0   ? "128"
                    : strcmp(key, "fake.attention.value_length") == 0 ? "96"
                                                                      : NULL;
    if (len) buf[0] = 0;
    return v ? snprintf(buf, len, "%s", v) : -1;
}
API int32_t llama_model_desc(const struct llama_model *m, char *buf, size_t len)
{
    return snprintf(buf, len, "fake 10M Q4_K%s", m->on_gpu ? " gpu" : "");
}

/* ---------- training ----------------------------------------------------- */

#if defined(FAKE_TRAIN)
/* from llama.h and ggml-opt.h of QVAC Fabric b9257 */
struct optimizer_params {
    struct {
        float alpha, beta1, beta2, eps, wd;
    } adamw;
    struct {
        float alpha, wd;
    } sgd;
};
struct tensor {
    const char *name;
    void *data;
};
struct llama_opt_params {
    uint32_t n_ctx_train;
    bool (*param_filter)(const struct tensor *, void *);
    void *param_filter_ud;
    struct optimizer_params (*get_opt_pars)(void *);
    void *get_opt_pars_ud;
    int optimizer_type;
    const char *checkpoint_path;
    bool load_optimizer_state, assistant_loss_only, flash_attn;
};
struct llama_lora_training_params {
    uint32_t target_modules;
    int32_t rank;
    float alpha, dropout, init_std;
    uint32_t seed;
};
struct dataset {
    struct tensor data, labels, masks;
    int64_t n;
};
struct result {
    double loss;
    int n;
};

API const char *ggml_get_name(const struct tensor *t) { return t->name; }
API void *ggml_get_data(const struct tensor *t) { return t->data; }

API struct dataset *ggml_opt_dataset_init(int type_data, int type_label, int64_t ne_data, int64_t ne_label, int64_t n, int64_t shard)
{
    struct dataset *d = calloc(1, sizeof(*d));
    if (!d || type_data != 26 || type_label != 26 || ne_data != ne_label || n != 1 || shard != 1) return free(d), NULL;
    d->n = ne_data;
    d->data.data = calloc((size_t)ne_data, sizeof(int32_t));
    d->labels.data = calloc((size_t)ne_data, sizeof(int32_t));
    return d;
}
API struct dataset *ggml_opt_dataset_init_with_masks(int type_data, int type_label, int type_mask, int64_t ne_data, int64_t ne_label,
                                                      int64_t ne_mask, int64_t n, int64_t shard)
{
    struct dataset *d = type_mask == 26 && ne_mask == ne_data ? ggml_opt_dataset_init(type_data, type_label, ne_data, ne_label, n, shard) : NULL;
    if (d) d->masks.data = calloc((size_t)ne_mask, sizeof(int32_t));
    return d;
}
API struct tensor *ggml_opt_dataset_masks(struct dataset *d) { return d->masks.data ? &d->masks : NULL; }
API void ggml_opt_dataset_free(struct dataset *d)
{
    free(d->masks.data);
    free(d->data.data);
    free(d->labels.data);
    free(d);
}
API struct tensor *ggml_opt_dataset_data(struct dataset *d) { return &d->data; }
API struct tensor *ggml_opt_dataset_labels(struct dataset *d) { return &d->labels; }
API struct result *ggml_opt_result_init(void) { return calloc(1, sizeof(struct result)); }
API void ggml_opt_result_free(struct result *r) { free(r); }
API void ggml_opt_result_reset(struct result *r) { r->loss = 0, r->n = 0; }
API void ggml_opt_result_loss(struct result *r, double *loss, double *uncertainty)
{
    *loss = r->n ? r->loss / r->n : 0;
    *uncertainty = 0;
}

API void *llama_get_memory(const struct llama_context *c) { return (void *)(uintptr_t)c; }
API void llama_memory_clear(void *memory, bool data)
{
    if (data) ((struct llama_context *)memory)->used = 0;
}

API struct adapter *llama_lora_training_init(struct llama_context *c, struct llama_model *m, const struct llama_lora_training_params *p)
{
    if (!c->to_train || c->flash != 0) return complain("not made for training"), NULL;
    if (p->target_modules != 0x7f || p->rank < 1 || p->alpha != 2.0f * (float)p->rank || p->dropout != 0 || p->init_std != 0.02f || !p->seed)
        return complain("adapter settings were damaged"), NULL;
    if (p->rank == 13) return complain("unlucky"), NULL;
    return c->adapter = new_adapter(m, 0);
}
API bool llama_lora_save_adapter(const struct adapter *a, const char *path, const struct llama_model *m)
{
    FILE *f = a->model == m ? open_file(path, "wb") : NULL;
    if (f && strstr(path, "halfway")) { /* the disk is full after the first bytes */
        fwrite("GGUF", 1, 4, f);
        fclose(f);
        return false;
    }
    int ok = f && fwrite("GGUFlora", 1, 8, f) == 8 && fwrite(&a->strength, sizeof(a->strength), 1, f) == 1;
    if (f && fclose(f) != 0) ok = 0;
    return ok;
}

static bool all_of_them(const struct tensor *t, void *unused) { return t && !unused; }
static struct optimizer_params default_rate(void *unused)
{
    struct optimizer_params p = {{1e-7f, 0.9f, 0.999f, 1e-8f, 0.01f}, {1e-7f, 0}};
    (void)unused;
    return p;
}
API struct llama_opt_params llama_opt_default_params(void)
{
    struct llama_opt_params p;
    memset(&p, 0, sizeof(p));
    p.param_filter = all_of_them;
    p.get_opt_pars = default_rate;
    return p;
}

/* As in a model of 12 blocks: which numbers the client lets the training change. */
static float learns(const struct llama_opt_params *p)
{
    static const struct tensor OF_THE_MODEL[] = {{"token_embd.weight", NULL}, {"blk.11.attn_q.weight", NULL}, {"output_norm.weight", NULL}};
    int n = 0;
    for (int i = 0; i < 3; i++)
        if (p->param_filter(&OF_THE_MODEL[i], p->param_filter_ud)) return -1;
    for (int i = 0; i < 12; i++) {
        char name[2][40];
        snprintf(name[0], 40, "blk.%d.attn_q.weight.lora_a", i);
        snprintf(name[1], 40, "blk.%d.attn_q.weight.lora_b", i);
        struct tensor a = {name[0], NULL}, b = {name[1], NULL};
        int both = p->param_filter(&a, p->param_filter_ud) + p->param_filter(&b, p->param_filter_ud);
        if (both == 1 || (n && !both)) return -1; /* the last blocks, and whole ones */
        n += both / 2;
    }
    return (float)n / 12.0f;
}
struct training {
    struct llama_opt_params p;
    float share;
};
API void llama_opt_init(struct llama_context *c, struct llama_model *m, struct llama_opt_params p)
{
    struct training *t = calloc(1, sizeof(*t));
    if (!t || c->model != m || p.n_ctx_train || p.optimizer_type || p.checkpoint_path || p.load_optimizer_state || p.flash_attn)
        complain("training settings were damaged"), stop_all();
    t->p = p;
    t->share = learns(&p);
    c->trainer = t;
}

API void llama_opt_epoch(struct llama_context *c, struct dataset *d, struct result *train, struct result *eval, int64_t split, void *a, void *b)
{
    struct training *t = c->trainer;
    const int32_t *in = d->data.data, *want = d->labels.data, *mask = d->masks.data;
    struct optimizer_params p = t->p.get_opt_pars(t->p.get_opt_pars_ud);
    int same = 0, counted = 0;
    take_time();
    if (t->p.assistant_loss_only != (mask != NULL)) complain("masks and settings do not go together"), stop_all();
    if (split != 1 || a || b || !eval || train->n || d->n != c->n_ctx || c->used || c->threads < 1 || c->really != c->threads) complain("called in another way"), stop_all();
    if (in[0] == 'C') stop_all();
    if (in[0] == 'X' || t->share < 0 || !(p.adamw.alpha > 0) || p.adamw.beta1 != 0.9f || p.adamw.beta2 != 0.999f || p.adamw.eps != 1e-8f ||
        p.adamw.wd != 0) {
        complain("device lost");
        return;
    }
    for (int64_t i = 0; i < d->n; i++) {
        if (i && in[i] != want[i - 1]) complain("the labels are not what comes next");
        if (mask && mask[i] != 0 && mask[i] != 1) complain("a mask that is neither yes nor no");
        if (mask && !mask[i]) continue;
        counted++;
        same += in[i] == want[i];
    }
    if (!counted) complain("nothing to learn");
    c->adapter->strength += 1000.0f * p.adamw.alpha * t->share * (float)same / (float)(counted ? counted : 1);
    train->loss = 3.0;
    train->n = 1;
}
#endif
