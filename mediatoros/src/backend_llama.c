/* Backend that runs GGUF models with llama.cpp, through its C interface.
 *
 * The library is opened at run time, from a path the user gives: nothing is
 * searched for, and nothing here has to be installed to build MediatorOS.
 *
 * llama.cpp takes its settings as structs passed by value, and those grow
 * from release to release. So they are never declared here. Both are handled
 * as a block larger than any version of them: the library fills in its own
 * defaults, a few fields at the very start are changed, and the block goes
 * back. All 64-bit calling conventions we build for pass a struct that size
 * in memory, where the library reads as much as it knows about. The start of
 * the block is checked against the known defaults first, and a library where
 * it looks different is refused instead of being given garbage.
 *
 * Status: run for real with release b13604 on Windows, on a CPU and through
 * Vulkan. The automatic tests use a stand-in (tests/fake_llama.c). */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#endif

#include "mediatoros/backend.h"
#include "files.h"
#include "threads.h"

#include <limits.h>
#include <math.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <psapi.h>
#else
#include <dlfcn.h>
#endif

_Static_assert(sizeof(void *) == 8, "the way settings are passed below only holds on 64-bit platforms");

typedef struct {
    uint64_t w[128]; /* 1 KB; the largest of the two is 0.2 KB today */
} params_block;

/* As in the header since 2024; the fields left NULL mean "carry on from the
 * last position, keep the scores of the last token only". */
typedef struct {
    int32_t n_tokens;
    int32_t *token;
    float *embd;
    int32_t *pos, *n_seq_id, **seq_id;
    int8_t *logits;
} llama_batch;

enum { LLAMA_LOG_ERROR = 4, LLAMA_LOG_CONT = 5 };

/* Tokens per call, and how many of them are worked on at once. The library's
 * own 512 reads no faster on the machine tried than 128, and takes 230 MB
 * more for every session. */
#define LLAMA_BATCH 2048
#define LLAMA_UBATCH 128

typedef struct {
    void (*backend_init)(void);
    void (*log_set)(void (*cb)(int level, const char *text, void *user), void *user);
    params_block (*model_default_params)(void);
    params_block (*context_default_params)(void);
    void *(*model_load_from_file)(const char *path, params_block params);
    void (*model_free)(void *model);
    void *(*init_from_model)(void *model, params_block params);
    void (*free)(void *ctx);
    void (*set_n_threads)(void *ctx, int32_t n, int32_t n_batch);
    int32_t (*decode)(void *ctx, llama_batch batch);
    float *(*get_logits_ith)(void *ctx, int32_t i);
    const void *(*model_get_vocab)(const void *model);
    int32_t (*vocab_n_tokens)(const void *vocab);
    bool (*vocab_is_eog)(const void *vocab, int32_t token);
    int32_t (*tokenize)(const void *vocab, const char *text, int32_t len, int32_t *out, int32_t max, bool add_special,
                        bool parse_special);
    int32_t (*token_to_piece)(const void *vocab, int32_t token, char *buf, int32_t len, int32_t lstrip, bool special);
    uint64_t (*model_size)(const void *model);
    int32_t (*model_n_layer)(const void *model);
    int32_t (*model_n_embd)(const void *model);
    int32_t (*model_n_head)(const void *model);
    int32_t (*model_n_head_kv)(const void *model);
    int32_t (*model_n_ctx_train)(const void *model);
    int32_t (*model_desc)(const void *model, char *buf, size_t len);
    int32_t (*model_meta_val_str)(const void *model, const char *key, char *buf, size_t len);
    uint64_t (*model_n_params)(const void *model);
    /* from the ggml library that comes with it; may be missing */
    void (*load_all_from_path)(const char *dir);
    size_t (*dev_count)(void);
    void *(*dev_get)(size_t i);
    const char *(*dev_name)(void *dev);
    /* only looked for when an adapter is asked for */
    void *(*adapter_lora_init)(void *model, const char *path);
    int32_t (*set_adapters_lora)(void *ctx, void **adapters, size_t n, float *scales);
    /* only looked for when a conversation is */
    const char *(*model_chat_template)(const void *model, const char *name);
    int32_t (*chat_apply_template)(const char *tmpl, const void *messages, size_t n, bool add_ass, char *buf, int32_t length);
} llama_api;

struct an_llama_model {
    llama_api api;
    void *lib, *model;
    void *adapter; /* freed with the model */
    const void *vocab;
    void *devices[2]; /* the list handed to the library, NULL-terminated; empty means CPU only */
    int n_vocab, ctx, threads;
    int words; /* only the vocabulary was loaded: it can turn text into tokens and no more */
    char folder[1024]; /* where the library is: what belongs to it is beside it */
    int32_t (*n_embd_inp)(const void *model); /* how many numbers a row has that is given in place of a token; NULL in a library without it */
    an_pick_opts pick; /* how its sessions choose the next token, if picking */
    int picking;
};

typedef struct {
    an_llama_model *m;
    void *ctx;
    int pos;
    an_picker *picker; /* NULL: the most likely token every time */
} llama_session;

/* ---------- loading the library ---------------------------------------- */

typedef void (*any_fn)(void);

#if defined(_WIN32)
static void *open_library(const char *path, char *folder, size_t folderlen)
{
    WCHAR w[1024], full[1024];
    char utf8[3072];
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, w, 1024)) return NULL;
    DWORD n = GetFullPathNameW(w, 1024, full, NULL);
    if (n == 0 || n >= 1024 || !WideCharToMultiByte(CP_UTF8, 0, full, -1, utf8, (int)sizeof(utf8), NULL, NULL)) return NULL;
    char *slash = strrchr(utf8, '\\');
    if (slash) *slash = '\0';
    if (an_strlcpy(folder, utf8, folderlen) != 0) return NULL;
    /* what it needs comes from its own folder or the system's, nowhere else */
    return (void *)LoadLibraryExW(full, NULL, LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
}

/* The path of a loaded DLL up to its last backslash; how long that is. */
static size_t folder_of(HMODULE m, WCHAR *out, DWORD max)
{
    DWORD n = GetModuleFileNameW(m, out, max);
    if (n == 0 || n >= max) return 0;
    while (n > 0 && out[n - 1] != L'\\') n--;
    out[n] = 0;
    return n;
}

static any_fn find_fn(void *lib, const char *name)
{
    WCHAR home[1024], its[1024];
    HMODULE all[1024];
    DWORD bytes = 0;
    any_fn fn = (any_fn)GetProcAddress((HMODULE)lib, name);
    if (fn || strncmp(name, "ggml_", 5) != 0) return fn;
    /* these live in DLLs that came in with the first one. What those are
     * called differs from build to build; they are in the same folder */
    size_t n = folder_of((HMODULE)lib, home, 1024);
    if (!n || !K32EnumProcessModules(GetCurrentProcess(), all, sizeof(all), &bytes)) return NULL;
    for (DWORD i = 0; !fn && i < bytes / sizeof(all[0]) && i < 1024; i++)
        if (folder_of(all[i], its, 1024) == n && _wcsicmp(home, its) == 0) fn = (any_fn)GetProcAddress(all[i], name);
    return fn;
}
#else
static void *open_library(const char *path, char *folder, size_t folderlen)
{
    char full[1200];
    /* without a slash dlopen would go looking for it */
    if (snprintf(full, sizeof(full), "%s%s", strchr(path, '/') ? "" : "./", path) >= (int)sizeof(full)) return NULL;
    if (an_strlcpy(folder, full, folderlen) != 0) return NULL;
    char *slash = strrchr(folder, '/');
    if (slash) *slash = '\0';
    return dlopen(full, RTLD_NOW | RTLD_LOCAL);
}

static any_fn find_fn(void *lib, const char *name)
{
    void *sym = dlsym(lib, name); /* looks through the libraries it needs as well */
    any_fn fn = NULL;
    memcpy(&fn, &sym, sizeof(fn)); /* C has no cast from an object pointer to a function */
    return fn;
}
#endif

static int lfail(char *err, size_t errlen, const char *fmt, const char *a, const char *b)
{
    if (err && errlen) snprintf(err, errlen, fmt, a ? a : "", b ? b : "");
    return -1;
}

#define NEED(field, name)                                                                                              \
    do {                                                                                                               \
        any_fn fn_ = find_fn(lib, name);                                                                               \
        if (!fn_) {                                                                                                    \
            *missing = name;                                                                                           \
            return -1;                                                                                                 \
        }                                                                                                              \
        memcpy(&api->field, &fn_, sizeof(fn_));                                                                        \
    } while (0)
#define WANT(field, name)                                                                                              \
    do {                                                                                                               \
        any_fn fn_ = find_fn(lib, name);                                                                               \
        memcpy(&api->field, &fn_, sizeof(fn_));                                                                        \
    } while (0)

static int bind_api(void *lib, llama_api *api, const char **missing)
{
    NEED(backend_init, "llama_backend_init");
    NEED(log_set, "llama_log_set");
    NEED(model_default_params, "llama_model_default_params");
    NEED(context_default_params, "llama_context_default_params");
    NEED(model_load_from_file, "llama_model_load_from_file");
    NEED(model_free, "llama_model_free");
    NEED(init_from_model, "llama_init_from_model");
    NEED(free, "llama_free");
    NEED(set_n_threads, "llama_set_n_threads");
    NEED(decode, "llama_decode");
    NEED(get_logits_ith, "llama_get_logits_ith");
    NEED(model_get_vocab, "llama_model_get_vocab");
    NEED(vocab_n_tokens, "llama_vocab_n_tokens");
    NEED(vocab_is_eog, "llama_vocab_is_eog");
    NEED(tokenize, "llama_tokenize");
    NEED(token_to_piece, "llama_token_to_piece");
    NEED(model_size, "llama_model_size");
    NEED(model_n_params, "llama_model_n_params");
    NEED(model_n_layer, "llama_model_n_layer");
    NEED(model_n_embd, "llama_model_n_embd");
    NEED(model_n_head, "llama_model_n_head");
    NEED(model_n_head_kv, "llama_model_n_head_kv");
    NEED(model_n_ctx_train, "llama_model_n_ctx_train");
    NEED(model_desc, "llama_model_desc");
    NEED(model_meta_val_str, "llama_model_meta_val_str");
    WANT(load_all_from_path, "ggml_backend_load_all_from_path");
    WANT(dev_count, "ggml_backend_dev_count");
    WANT(dev_get, "ggml_backend_dev_get");
    WANT(dev_name, "ggml_backend_dev_name");
    return 0;
}

static int bind_adapter_api(void *lib, llama_api *api, const char **missing)
{
    NEED(adapter_lora_init, "llama_adapter_lora_init");
    NEED(set_adapters_lora, "llama_set_adapters_lora");
    return 0;
}

/* The library reports problems only through its log. While a model is being
 * opened, the last error it logs is kept to show to the user. Each thread has
 * its own, as others may be running a model at the same time. */
#if defined(_MSC_VER) && !defined(__clang__)
#define PER_THREAD __declspec(thread)
#else
#define PER_THREAD _Thread_local
#endif
static PER_THREAD struct {
    int on, last_level;
    char text[300];
} g_log;

/* Two devices may load a model at the same time. Setting up the library and
 * finding its devices is not meant for that, so opening is one at a time. */
static an_static_lock g_opening = AN_STATIC_LOCK;

static void on_log(int level, const char *text, void *user)
{
    (void)user;
    if (!g_log.on || !text) return;
    if (level == LLAMA_LOG_ERROR) an_strlcpy(g_log.text, text, sizeof(g_log.text));
    else if (level == LLAMA_LOG_CONT && g_log.last_level == LLAMA_LOG_ERROR) {
        size_t have = strlen(g_log.text);
        an_strlcpy(g_log.text + have, text, sizeof(g_log.text) - have);
    }
    if (level != LLAMA_LOG_CONT) g_log.last_level = level;
}

static uint32_t get_u32(const params_block *b, size_t offset)
{
    uint32_t v;
    memcpy(&v, (const char *)b->w + offset, sizeof(v));
    return v;
}

static void set_u32(params_block *b, size_t offset, uint32_t v) { memcpy((char *)b->w + offset, &v, sizeof(v)); }

/* ---------- models ----------------------------------------------------- */

/* Fills devices[] for the wanted name. NULL or "cpu" leaves it empty. */
static int pick_device(an_llama_model *m, const char *want, char *err, size_t errlen)
{
    char names[200] = "";
    if (!want || strcmp(want, "cpu") == 0) return 0;
    size_t n = m->api.dev_count && m->api.dev_get && m->api.dev_name ? m->api.dev_count() : 0;
    for (size_t i = 0; i < n; i++) {
        void *dev = m->api.dev_get(i);
        const char *name = dev ? m->api.dev_name(dev) : NULL;
        if (!name) continue;
        if (strcmp(name, want) == 0) {
            m->devices[0] = dev;
            return 0;
        }
        size_t have = strlen(names);
        snprintf(names + have, sizeof(names) - have, "%s%s", have ? ", " : "", name);
    }
    return lfail(err, errlen, "this llama.cpp has no device \"%s\"; it has: %s", want, names[0] ? names : "none it can name");
}

/* A GPU driver compiles its programs when they are first used, which takes
 * seconds. That belongs to loading the model, not to somebody's first
 * request, nor to a measured step. llama.cpp has a program for each number
 * of tokens up to 8, and others for more. */
static int warm_up(an_llama_model *m)
{
    static const int GPU[] = {128, 32, 8, 7, 6, 5, 4, 3, 2, 1}, CPU[] = {32, 1};
    const int *sizes = m->devices[0] ? GPU : CPU;
    int n = m->devices[0] ? 10 : 2, bad = 0;
    int32_t tok[128];
    void *s = AN_BACKEND_LLAMA.session_new(m);
    if (!s) return -1;
    for (int i = 0; i < 128; i++) tok[i] = i % m->n_vocab;
    for (int i = 0, used = 0; i < n && !bad; i++) {
        if (sizes[i] > m->ctx - used) continue;
        used += sizes[i];
        bad = AN_BACKEND_LLAMA.eval(s, tok, sizes[i]) != 0 || AN_BACKEND_LLAMA.next_token(s) < 0;
    }
    AN_BACKEND_LLAMA.session_free(s);
    return bad ? -1 : 0;
}

static int bind_chat_api(void *lib, llama_api *api, const char **missing)
{
    NEED(model_chat_template, "llama_model_chat_template");
    NEED(chat_apply_template, "llama_chat_apply_template");
    return 0;
}

static const char *last_error(void)
{
    g_log.text[strcspn(g_log.text, "\r\n")] = '\0';
    return g_log.text[0] ? g_log.text : "no reason given";
}

enum { TO_RUN, TO_TRAIN, FOR_WORDS, FOR_SIZES };

static an_llama_model *open_locked(const an_llama_opts *o, int what_for, char *err, size_t errlen)
{
    char folder[1024];
    const char *missing = NULL;
    if (!o || !o->library || !o->gguf || o->ctx < 0 || o->threads < 0) {
        lfail(err, errlen, "a llama.cpp library and a model file are needed", NULL, NULL);
        return NULL;
    }
    an_llama_model *m = (an_llama_model *)calloc(1, sizeof(*m));
    if (!m) {
        lfail(err, errlen, "out of memory", NULL, NULL);
        return NULL;
    }
    /* never closed again: it starts threads and registers its parts for the
     * life of the process */
    void *lib = open_library(o->library, folder, sizeof(folder));
    if (!lib) {
        lfail(err, errlen, "cannot open the library %s, or something it needs", o->library, NULL);
        goto fail;
    }
    m->lib = lib;
    an_strlcpy(m->folder, folder, sizeof(m->folder));
    any_fn rows = find_fn(lib, "llama_model_n_embd_inp");
    memcpy(&m->n_embd_inp, &rows, sizeof(rows));
    if (bind_api(lib, &m->api, &missing) != 0 || (o->adapter && bind_adapter_api(lib, &m->api, &missing) != 0)) {
        lfail(err, errlen, "%s has no function %s: not a llama.cpp this version can use", o->library, missing);
        goto fail;
    }
    g_log.on = 1;
    g_log.last_level = 0;
    g_log.text[0] = '\0';
    m->api.log_set(on_log, NULL);
    m->api.backend_init();
    if (m->api.load_all_from_path) m->api.load_all_from_path(folder); /* the code for each kind of processor */

    params_block mp = m->api.model_default_params(), cp = m->api.context_default_params();
    /* model: device list, buffer overrides, layers on the GPU (all).
     * context: length, batch, micro-batch, sequences. */
    if (mp.w[0] != 0 || mp.w[1] != 0 || get_u32(&mp, 16) != UINT32_MAX || get_u32(&cp, 0) != 512 ||
        get_u32(&cp, 4) != 2048 || get_u32(&cp, 8) != 512 || get_u32(&cp, 12) != 1) {
        lfail(err, errlen, "%s arranges its settings in a way this version does not know", o->library, NULL);
        goto fail;
    }
    if (pick_device(m, o->device, err, errlen) != 0) goto fail;
    void *list = m->devices;
    memcpy(&mp.w[0], &list, sizeof(list));
    if (what_for != TO_RUN) {
        /* Five switches: the first loads the vocabulary alone. The third has
         * weights rearranged for speed, and then nothing can be learned
         * through them. */
        unsigned char *sw = (unsigned char *)mp.w + 72;
        if (sw[0] || sw[1] || sw[2] != 1 || sw[3] || sw[4]) {
            lfail(err, errlen, "%s arranges its settings in a way this version does not know", o->library, NULL);
            goto fail;
        }
        if (what_for == TO_TRAIN) sw[2] = 0;
        else if (what_for == FOR_WORDS) sw[0] = 1, m->words = 1;
        else m->words = 1; /* FOR_SIZES: loaded in full, as the library reads a model's sizes only then, and never run */
    }
    m->model = m->api.model_load_from_file(o->gguf, mp);
    if (!m->model) {
        lfail(err, errlen, "cannot load the model %s: %s", o->gguf, last_error());
        goto fail;
    }
    if (o->adapter) {
        g_log.text[0] = '\0';
        m->adapter = m->api.adapter_lora_init(m->model, o->adapter);
        if (!m->adapter) {
            lfail(err, errlen, "cannot use the adapter %s with this model: %s", o->adapter, last_error());
            goto fail;
        }
    }
    m->vocab = m->api.model_get_vocab(m->model);
    m->n_vocab = m->vocab ? m->api.vocab_n_tokens(m->vocab) : 0;
    int longest = m->api.model_n_ctx_train(m->model);
    m->ctx = o->ctx > 0 ? o->ctx : 4096;
    if (longest > 0 && m->ctx > longest) m->ctx = longest;
    m->threads = o->threads > 0 ? o->threads : (an_online_cores() + 1) / 2; /* two threads on one core get in each other's way */
    if (m->n_vocab <= 0) {
        lfail(err, errlen, "%s has no vocabulary", o->gguf, NULL);
        goto fail;
    }
    if (!m->words && warm_up(m) != 0) {
        lfail(err, errlen, "the model %s was loaded but does not run: %s", o->gguf, last_error());
        goto fail;
    }
    g_log.on = 0;
    return m;
fail:
    g_log.on = 0;
    if (m->model) m->api.model_free(m->model);
    free(m);
    return NULL;
}

an_llama_model *an_llama_open(const an_llama_opts *o, char *err, size_t errlen)
{
    an_static_lock_take(&g_opening);
    an_llama_model *m = open_locked(o, TO_RUN, err, errlen);
    an_static_lock_drop(&g_opening);
    return m;
}

an_llama_model *an_llama_open_words(const an_llama_opts *o, char *err, size_t errlen)
{
    an_llama_opts mine;
    if (o) mine = *o, mine.adapter = NULL, mine.device = "cpu";
    an_static_lock_take(&g_opening);
    an_llama_model *m = open_locked(o ? &mine : NULL, FOR_WORDS, err, errlen);
    an_static_lock_drop(&g_opening);
    return m;
}

an_llama_model *an_llama_open_sizes(const an_llama_opts *o, char *err, size_t errlen)
{
    an_llama_opts mine;
    if (o) mine = *o, mine.adapter = NULL, mine.device = "cpu";
    an_static_lock_take(&g_opening);
    an_llama_model *m = open_locked(o ? &mine : NULL, FOR_SIZES, err, errlen);
    an_static_lock_drop(&g_opening);
    return m;
}

void an_llama_close(an_llama_model *m)
{
    if (!m) return;
    m->api.model_free(m->model);
    free(m);
}

/* A number from the model file, named after its kind of model, or dflt. */
static double file_number(const an_llama_model *m, const char *what, double dflt)
{
    char kind[64], key[160], val[32], *end;
    if (m->api.model_meta_val_str(m->model, "general.architecture", kind, sizeof(kind)) < 1) return dflt;
    snprintf(key, sizeof(key), "%s.%s", kind, what);
    if (m->api.model_meta_val_str(m->model, key, val, sizeof(val)) < 1) return dflt;
    double v = strtod(val, &end);
    return *end || !(v >= 1 && v <= 1e6) ? dflt : v;
}

/* The weights as the planner sees them. Real files mix precisions, 4.8 bits a
 * weight on average for example. The planner knows whole classes, so this
 * takes the class just below and as many weights as fill the file's size:
 * the bytes to read are right, the arithmetic comes out a little high. */
static void llama_describe(const void *model, an_model *out)
{
    const an_llama_model *m = (const an_llama_model *)model;
    double bytes = (double)m->api.model_size(m->model), params = (double)m->api.model_n_params(m->model);
    double avg = params > 0 ? bytes * 8.0 / params : 0.0;
    int heads = m->api.model_n_head(m->model), kv_heads = m->api.model_n_head_kv(m->model);
    double width = m->api.model_n_embd(m->model), head = heads > 0 ? width / heads : 0;
    memset(out, 0, sizeof(*out));
    m->api.model_desc(m->model, out->name, sizeof(out->name));
    out->name[sizeof(out->name) - 1] = '\0';
    out->name[an_utf8_valid_len(out->name, strlen(out->name))] = '\0';
    if (!out->name[0]) an_strlcpy(out->name, "gguf", sizeof(out->name));
    out->bits = avg >= 32 ? 32 : avg >= 16 ? 16 : avg >= 8 ? 8 : 4;
    out->params = bytes * 8.0 / out->bits;
    out->n_layers = m->api.model_n_layer(m->model);
    /* What is cached: several heads often share one set of keys and values,
     * and a head can be wider or narrower than its share of the model. */
    double cached = (file_number(m, "attention.key_length", head) + file_number(m, "attention.value_length", head)) / 2;
    if (kv_heads < 1 || kv_heads > heads) kv_heads = heads;
    if (heads > 0) cached *= kv_heads;
    else cached = width;
    out->d_model = cached >= 1 ? (int)cached : 1;
    out->kv_bits = 16;
    /* Working memory: mostly the scores of every token of a step for every
     * word. An estimate: with a 0.6B model on the CPU it is 134 MB per
     * session where 131 were measured. */
    out->session_bytes = (uint64_t)LLAMA_UBATCH * ((uint64_t)m->n_vocab + 8u * (uint64_t)width) * 4u + (56u << 20);
}

static int llama_vocab(const void *model) { return ((const an_llama_model *)model)->n_vocab; }
static int llama_ctx(const void *model) { return ((const an_llama_model *)model)->ctx; }

static int llama_tokenize(const void *model, const char *text, size_t len, int32_t *out, int max)
{
    const an_llama_model *m = (const an_llama_model *)model;
    if (len > INT_MAX || max < 1) return -1;
    /* markers such as <|end|> in the text stay plain text: it may come from anyone */
    int32_t n = m->api.tokenize(m->vocab, text, (int32_t)len, out, max, 1, 0);
    return n >= 0 && n <= max ? n : -1;
}

static int llama_piece(const void *model, int32_t token, char *out, size_t max)
{
    const an_llama_model *m = (const an_llama_model *)model;
    if (token < 0 || token >= m->n_vocab || max > INT_MAX) return -1;
    int32_t n = m->api.token_to_piece(m->vocab, token, out, (int32_t)max, 0, 0);
    return n >= 0 && (size_t)n <= max ? n : -1;
}

static int llama_is_end(const void *model, int32_t token)
{
    const an_llama_model *m = (const an_llama_model *)model;
    return m->api.vocab_is_eog(m->vocab, token) != 0;
}

/* ---------- sessions --------------------------------------------------- */

static void *llama_session_new(void *model)
{
    an_llama_model *m = (an_llama_model *)model;
    llama_session *s = m->words ? NULL : (llama_session *)calloc(1, sizeof(*s));
    if (!s) return NULL;
    params_block cp = m->api.context_default_params();
    set_u32(&cp, 0, (uint32_t)m->ctx);
    set_u32(&cp, 8, LLAMA_UBATCH);
    s->m = m;
    s->ctx = m->api.init_from_model(m->model, cp);
    float full = 1.0f;
    if (s->ctx && m->adapter && m->api.set_adapters_lora(s->ctx, &m->adapter, 1, &full) != 0) {
        m->api.free(s->ctx);
        s->ctx = NULL;
    }
    if (s->ctx && m->picking && !(s->picker = an_picker_new(&m->pick, m->n_vocab, NULL, 0))) {
        m->api.free(s->ctx);
        s->ctx = NULL;
    }
    if (!s->ctx) {
        free(s);
        return NULL;
    }
    m->api.set_n_threads(s->ctx, m->threads, m->threads);
    return s;
}

static void llama_session_free(void *session)
{
    llama_session *s = (llama_session *)session;
    if (!s) return;
    s->m->api.free(s->ctx);
    an_picker_free(s->picker);
    free(s);
}

static int llama_eval(void *session, const int32_t *tokens, int n)
{
    llama_session *s = (llama_session *)session;
    int32_t part[LLAMA_BATCH];
    if (n < 1 || n > s->m->ctx - s->pos) return -1;
    for (int i = 0; i < n; i++)
        if (tokens[i] < 0 || tokens[i] >= s->m->n_vocab) return -1;
    while (n > 0) {
        llama_batch b;
        int take = n < LLAMA_BATCH ? n : LLAMA_BATCH;
        memset(&b, 0, sizeof(b));
        memcpy(part, tokens, (size_t)take * sizeof(part[0])); /* the library asks for memory it may write to */
        b.n_tokens = take;
        b.token = part;
        if (s->m->api.decode(s->ctx, b) != 0) return -1;
        s->pos += take;
        tokens += take;
        n -= take;
    }
    return 0;
}

static int llama_next_token(void *session)
{
    llama_session *s = (llama_session *)session;
    const float *p = s->pos > 0 ? s->m->api.get_logits_ith(s->ctx, -1) : NULL; /* waits for a GPU to finish */
    int best = 0;
    if (!p) return -1;
    if (s->picker) return an_picker_next(s->picker, p);
    for (int i = 1; i < s->m->n_vocab; i++)
        if (p[i] > p[best]) best = i;
    return best;
}

int an_llama_pick(an_llama_model *m, const an_pick_opts *o, char *err, size_t errlen)
{
    an_picker *tried = m && o ? an_picker_new(o, m->n_vocab, err, errlen) : NULL;
    if (!m || (o && !tried)) {
        if (!m && err && errlen) snprintf(err, errlen, "no model");
        return -1;
    }
    an_picker_free(tried);
    m->picking = o != NULL;
    if (o) m->pick = *o;
    return 0;
}

const an_backend AN_BACKEND_LLAMA = {"llama.cpp",    llama_session_new, llama_session_free, llama_eval,  llama_next_token,
                                     llama_vocab,    llama_ctx,         llama_describe,     llama_tokenize, llama_piece,
                                     llama_is_end};

/* ---------- conversations ----------------------------------------------- */

#define MAX_TURNS 64
#define FRAME_BYTES 65536

typedef struct {
    const char *role, *content;
} chat_message;

/* The format around the texts: buf gets the whole conversation with a short
 * mark in place of each text, at[i] where that is. The texts themselves are
 * put in as tokens later, so they cannot be mistaken for part of the format.
 * Returns the length, or -1. */
static int chat_frame(const an_llama_model *m, const an_turn *turns, int n, int answer_next, char *buf, int *at, int *len)
{
    chat_message msg[MAX_TURNS];
    char mark[MAX_TURNS][16];
    const char *format = m->api.model_chat_template(m->model, NULL), *from = buf;
    if (!format) return -1;
    for (int i = 0; i < n; i++) {
        snprintf(mark[i], sizeof(mark[i]), "{mediatoros#%d}", i);
        msg[i].role = turns[i].role;
        msg[i].content = mark[i];
    }
    int32_t total = m->api.chat_apply_template(format, msg, (size_t)n, answer_next, buf, FRAME_BYTES - 1);
    if (total < 1 || total >= FRAME_BYTES) return -1;
    buf[total] = '\0';
    for (int i = 0; i < n; i++) {
        const char *p = strstr(from, mark[i]);
        if (!p) return -1;
        at[i] = (int)(p - buf);
        len[i] = (int)strlen(mark[i]);
        from = p + len[i];
    }
    return total;
}

typedef struct {
    const an_llama_model *m;
    int32_t *out;
    int8_t *learn;
    int n, max;
} token_list;

enum { MAX_GAP = 4 }; /* spaces a format may put before an answer that is there */

/* is_format: marks such as the end of a turn count. Otherwise they are plain
 * letters. */
static int add_tokens(token_list *l, const char *text, size_t len, int is_format, int learn)
{
    if (!len) return 0;
    if (len > INT32_MAX) return -1;
    int32_t n = l->m->api.tokenize(l->m->vocab, text, (int32_t)len, l->out + l->n, l->max - l->n, l->n == 0, is_format);
    if (n < 0 || n > l->max - l->n) return -1;
    for (int i = 0; l->learn && i < n; i++) l->learn[l->n + i] = (int8_t)learn;
    l->n += n;
    return 0;
}

/* A picture, in front of what the user says first. Its rows come out as
 * tokens from `rows_from` on. */
static int add_seen(token_list *l, const an_seen *seen, int rows_from)
{
    if (l->n == 0) { /* the mark a text starts with, if the model has one, comes before anything */
        int32_t n = l->m->api.tokenize(l->m->vocab, "", 0, l->out, l->max, 1, 1);
        if (n < 0 || n > l->max) return -1;
        for (int i = 0; l->learn && i < n; i++) l->learn[i] = 0;
        l->n = n;
    }
    if (seen->n > l->max - l->n) return -1;
    for (int i = 0; i < seen->n; i++) {
        l->out[l->n] = seen->tokens[i] >= 0 ? seen->tokens[i] : rows_from - seen->tokens[i] - 1;
        if (l->learn) l->learn[l->n] = 0;
        l->n++;
    }
    return 0;
}

static int chat_tokens(void *model, const an_turn *turns, int n, const an_seen *seen, int first_row, int32_t *out, int8_t *learn, int max, char *err,
                       size_t errlen)
{
    an_llama_model *m = (an_llama_model *)model;
    const char *missing = NULL;
    int at[MAX_TURNS], len[MAX_TURNS], at2[MAX_TURNS], len2[MAX_TURNS], first = 0, rc = -1, user = 0, gap = 0;
    token_list l = {m, out, learn, 0, max};
    if (!m || !turns || !out || n < 1 || n > MAX_TURNS || max < 1) return lfail(err, errlen, "a conversation has 1 to 64 turns", NULL, NULL);
    for (int i = 0; i < n; i++)
        if (!turns[i].role || !turns[i].text) return lfail(err, errlen, "a conversation has 1 to 64 turns", NULL, NULL);
    while (user < n && strcmp(turns[user].role, "user") != 0) user++;
    if (seen && (user == n || seen->n < 1 || first_row < 0 || first_row > INT32_MAX - m->n_vocab - seen->n_rows))
        return lfail(err, errlen, "a picture goes with what the user says, and nobody says anything", NULL, NULL);
    int plain = 0; /* a text as it stands */
    for (int i = 0; i < n; i++) plain += strcmp(turns[i].role, AN_ROLE_GIVEN) == 0 || strcmp(turns[i].role, AN_ROLE_WANTED) == 0;
    if (plain) {
        if (seen || n > 2 || strcmp(turns[0].role, AN_ROLE_GIVEN) != 0 || (n == 2 && strcmp(turns[1].role, AN_ROLE_WANTED) != 0))
            return lfail(err, errlen, "a text as it stands is what is given, and then what is wanted after it", NULL, NULL);
        for (int i = 0; i < n; i++) {
            if (add_tokens(&l, turns[i].text, strlen(turns[i].text), 1, i == 1) == 0) continue;
            if (err && errlen) snprintf(err, errlen, "it does not fit in %d tokens", max);
            return -1;
        }
        return l.n;
    }
    if (bind_chat_api(m->lib, &m->api, &missing) != 0)
        return lfail(err, errlen, "this llama.cpp has no function %s", missing, NULL);
    char *buf = (char *)malloc(2 * FRAME_BYTES);
    if (!buf) return lfail(err, errlen, "out of memory", NULL, NULL);
    int answered = strcmp(turns[n - 1].role, "assistant") == 0;
    int total = chat_frame(m, turns, n, !answered, buf, at, len);
    if (total < 0) {
        lfail(err, errlen, "this model has no chat format, or one the library does not know", NULL, NULL);
        goto done;
    }
    /* What stands before an answer that is there has to be what stands before
     * one that is still to come, or it would learn to answer something else.
     * Some formats (SmolVLM's "Assistant: ") put spaces before an answer that
     * is there and none where one is to come: the model writes them itself, as
     * the start of its answer. They are then taken as part of the answer, and
     * learned with it. */
    while (first < n && strcmp(turns[first].role, "assistant") != 0) first++;
    if (first > 0 && first < n) {
        char *ask = buf + FRAME_BYTES;
        int t = chat_frame(m, turns, first, 1, ask, at2, len2);
        gap = t > 0 ? at[first] - t : -1;
        /* that the gap is spaces is looked at below, before every answer */
        if (gap < 0 || gap > MAX_GAP || memcmp(ask, buf, (size_t)t) != 0) {
            lfail(err, errlen, "the chat format of this model writes answers in a way that cannot be trained yet", NULL, NULL);
            goto done;
        }
    }
    for (int i = 0, from = 0; i <= n; i++) {
        int to = i < n ? at[i] : total, start = l.n;
        int lead = i < n && strcmp(turns[i].role, "assistant") == 0 ? gap : 0;
        for (int j = 1; j <= lead; j++) {
            if (to - j >= from && buf[to - j] == ' ') continue;
            lfail(err, errlen, "the chat format of this model writes answers in a way that cannot be trained yet", NULL, NULL);
            goto done;
        }
        to -= lead;
        if (add_tokens(&l, buf + from, (size_t)(to - from), 1, 0) != 0) goto full;
        if (learn && i > 0 && strcmp(turns[i - 1].role, "assistant") == 0) { /* also when to stop */
            int end = start;
            while (end < l.n && !m->api.vocab_is_eog(m->vocab, out[end])) end++;
            if (end == l.n) {
                lfail(err, errlen, "the chat format of this model has no mark for the end of an answer", NULL, NULL);
                goto done;
            }
            for (int j = start; j <= end; j++) learn[j] = 1;
        }
        if (i == n) break;
        if (seen && i == user && add_seen(&l, seen, m->n_vocab + first_row) != 0) goto full;
        if (lead) { /* the spaces and the answer as one text, since a space is often one token with the word after it */
            size_t text = strlen(turns[i].text);
            char *whole = (char *)malloc((size_t)lead + text + 1);
            if (!whole) {
                lfail(err, errlen, "out of memory", NULL, NULL);
                goto done;
            }
            memset(whole, ' ', (size_t)lead);
            memcpy(whole + lead, turns[i].text, text + 1);
            int added = add_tokens(&l, whole, (size_t)lead + text, 0, 1);
            free(whole);
            if (added != 0) goto full;
        } else if (add_tokens(&l, turns[i].text, strlen(turns[i].text), 0, strcmp(turns[i].role, "assistant") == 0) != 0) goto full;
        from = at[i] + len[i];
    }
    rc = l.n;
    goto done;
full:
    if (err && errlen) snprintf(err, errlen, "it does not fit in %d tokens", max);
done:
    free(buf);
    return rc;
}

int an_llama_mark(void *model, const char *mark)
{
    const an_llama_model *m = (const an_llama_model *)model;
    int32_t two[2];
    if (!m || !mark || !mark[0] || strlen(mark) > 256) return -1;
    return m->api.tokenize(m->vocab, mark, (int32_t)strlen(mark), two, 2, 0, 1) == 1 ? two[0] : -1;
}

int an_llama_piece_marks(void *model, int32_t token, char *out, size_t max)
{
    const an_llama_model *m = (const an_llama_model *)model;
    if (!m || token < 0 || token >= m->n_vocab || max > INT_MAX) return -1;
    int32_t n = m->api.token_to_piece(m->vocab, token, out, (int32_t)max, 0, 1);
    return n >= 0 && (size_t)n <= max ? n : -1;
}

int an_llama_chat(void *model, const an_turn *turns, int n, int32_t *out, int8_t *learn, int max, char *err, size_t errlen)
{
    return chat_tokens(model, turns, n, NULL, 0, out, learn, max, err, errlen);
}

int an_llama_chat_seen(void *model, const an_turn *turns, int n, const an_seen *seen, int first_row, int32_t *out, int8_t *learn, int max, char *err,
                       size_t errlen)
{
    if (!seen || !seen->tokens) return lfail(err, errlen, "a picture is needed", NULL, NULL);
    return chat_tokens(model, turns, n, seen, first_row, out, learn, max, err, errlen);
}

/* ---------- pictures ---------------------------------------------------- */

/* The part of llama.cpp that looks at pictures is a library of its own, mtmd,
 * next to the first. What follows is its header of release b13604 by hand,
 * as far as it is used. Its settings are found as the first library's are: by
 * where they stand, and held against what they are when nothing is asked for,
 * since the header says of itself that it may change. */
#if defined(_WIN32)
#define EYES_LIBRARY "\\mtmd.dll"
#elif defined(__APPLE__)
#define EYES_LIBRARY "/libmtmd.dylib"
#else
#define EYES_LIBRARY "/libmtmd.so"
#endif

enum { EYES_TEXT = 0, EYES_IMAGE = 1 };
#define SEEN_MOST 16384 /* tokens and rows one picture may come as */

typedef struct {
    void *bitmap, *video;
} eyes_wrapper;

typedef struct {
    const char *text;
    size_t text_len;
    bool add_special, parse_special;
} eyes_text;

typedef struct {
    params_block (*context_params_default)(void);
    void *(*init_from_file)(const char *mmproj, const void *text_model, params_block params);
    void (*free)(void *ctx);
    bool (*support_vision)(const void *ctx);
    const char *(*default_marker)(void);
    params_block (*init_opt_default)(void);
    eyes_wrapper (*bitmap_from_buf)(const void *ctx, const unsigned char *buf, size_t len, bool placeholder, params_block opt);
    void (*bitmap_free)(void *bitmap);
    bool (*bitmap_is_audio)(const void *bitmap);
    void (*video_free)(void *video);
    void *(*chunks_init)(void);
    size_t (*chunks_size)(const void *chunks);
    const void *(*chunks_get)(const void *chunks, size_t i);
    void (*chunks_free)(void *chunks);
    int (*chunk_type)(const void *chunk);
    const int32_t *(*chunk_tokens_text)(const void *chunk, size_t *n);
    size_t (*chunk_n_tokens)(const void *chunk);
    int32_t (*chunk_n_pos)(const void *chunk);
    int32_t (*tokenize)(const void *ctx, void *chunks, const eyes_text *text, const void *const *bitmaps, size_t n);
    int32_t (*encode_chunk)(void *ctx, const void *chunk);
    float *(*output_embd)(void *ctx);
    bool (*use_non_causal)(const void *ctx, const void *chunk);
    bool (*use_mrope)(const void *ctx);
    void (*log_set)(void (*cb)(int level, const char *text, void *user), void *user);
} eyes_api;

struct an_llama_eyes {
    an_llama_model *m;
    eyes_api api;
    void *ctx;
    int width;
    char marker[32];
};

static int bind_eyes_api(void *lib, eyes_api *api, const char **missing)
{
    NEED(context_params_default, "mtmd_context_params_default");
    NEED(init_from_file, "mtmd_init_from_file");
    NEED(free, "mtmd_free");
    NEED(support_vision, "mtmd_support_vision");
    NEED(default_marker, "mtmd_default_marker");
    NEED(init_opt_default, "mtmd_helper_init_opt_default");
    NEED(bitmap_from_buf, "mtmd_helper_bitmap_init_from_buf");
    NEED(bitmap_free, "mtmd_bitmap_free");
    NEED(bitmap_is_audio, "mtmd_bitmap_is_audio");
    NEED(video_free, "mtmd_helper_video_free");
    NEED(chunks_init, "mtmd_input_chunks_init");
    NEED(chunks_size, "mtmd_input_chunks_size");
    NEED(chunks_get, "mtmd_input_chunks_get");
    NEED(chunks_free, "mtmd_input_chunks_free");
    NEED(chunk_type, "mtmd_input_chunk_get_type");
    NEED(chunk_tokens_text, "mtmd_input_chunk_get_tokens_text");
    NEED(chunk_n_tokens, "mtmd_input_chunk_get_n_tokens");
    NEED(chunk_n_pos, "mtmd_input_chunk_get_n_pos");
    NEED(tokenize, "mtmd_tokenize");
    NEED(encode_chunk, "mtmd_encode_chunk");
    NEED(output_embd, "mtmd_get_output_embd");
    NEED(use_non_causal, "mtmd_decode_use_non_causal");
    NEED(use_mrope, "mtmd_decode_use_mrope");
    NEED(log_set, "mtmd_helper_log_set"); /* sets the one below it too */
    return 0;
}

/* Keeps the errors the library logs from here until g_log.on is 0 again. */
static void listen(void)
{
    g_log.on = 1;
    g_log.last_level = 0;
    g_log.text[0] = '\0';
}

an_llama_eyes *an_llama_eyes_open(an_llama_model *m, const char *mmproj, int threads, char *err, size_t errlen)
{
    char path[1100], folder[1024];
    const char *missing = NULL;
    if (!m || !mmproj || threads < 0) {
        lfail(err, errlen, "a model and the file of its part that looks at pictures are needed", NULL, NULL);
        return NULL;
    }
    an_llama_eyes *e = (an_llama_eyes *)calloc(1, sizeof(*e));
    if (!e) {
        lfail(err, errlen, "out of memory", NULL, NULL);
        return NULL;
    }
    e->m = m;
    an_static_lock_take(&g_opening);
    /* in the first library, if it was built that way; as a rule in one beside it, which then stays loaded as well */
    void *lib = m->lib;
    if (!find_fn(lib, "mtmd_init_from_file")) {
        lib = snprintf(path, sizeof(path), "%s" EYES_LIBRARY, m->folder) < (int)sizeof(path) ? open_library(path, folder, sizeof(folder)) : NULL;
        if (!lib) {
            lfail(err, errlen, "this llama.cpp has nothing that looks at pictures: %s is not there, or cannot be opened", path, NULL);
            goto fail;
        }
    }
    if (bind_eyes_api(lib, &e->api, &missing) != 0 || (!m->n_embd_inp && (missing = "llama_model_n_embd_inp") != NULL)) {
        lfail(err, errlen, "this llama.cpp has no function %s: not one whose way with pictures this version can use", missing, NULL);
        goto fail;
    }
    /* Asked before anything is opened: the library reads how wide a model's rows are only when it loads
     * the model in full. Of one opened for its words alone it says 0, and then does not check either
     * whether the file fits the model. */
    if (m->n_embd_inp(m->model) < 1) {
        lfail(err, errlen, "the model was opened for its words alone, and then the library does not say how wide its rows are: %s",
              "it has to be opened with its sizes", NULL);
        goto fail;
    }
    params_block p = e->api.context_params_default();
    unsigned char *b = (unsigned char *)p.w;
    const char *marker = e->api.default_marker(), *theirs;
    memcpy(&theirs, b + 32, sizeof(theirs));
    /* as they come: the GPU on, no device named, times printed, four threads, the mark that stands for a
     * picture in a text, and at most 1024 rows at once */
    if (b[0] != 1 || p.w[1] != 0 || b[16] != 1 || get_u32(&p, 20) != 4 || !marker || theirs != marker || get_u32(&p, 72) != 1024 ||
        strlen(marker) >= sizeof(e->marker)) {
        lfail(err, errlen, "the part of this llama.cpp that looks at pictures arranges its settings in a way this version does not know", NULL, NULL);
        goto fail;
    }
    b[0] = 0; /* on the CPU: what is trained here is trained there */
    b[16] = 0;
    set_u32(&p, 20, (uint32_t)(threads > 0 ? threads : m->threads));
    listen();
    e->api.log_set(on_log, NULL);
    e->ctx = e->api.init_from_file(mmproj, m->model, p);
    if (!e->ctx) {
        lfail(err, errlen, "cannot open %s as the part of this model that looks at pictures: %s", mmproj, last_error());
        goto fail;
    }
    e->width = m->n_embd_inp(m->model);
    if (!e->api.support_vision(e->ctx) || e->width < 1 || e->width > 65536) {
        lfail(err, errlen, "%s does not look at pictures", mmproj, NULL);
        goto fail;
    }
    an_strlcpy(e->marker, marker, sizeof(e->marker));
    g_log.on = 0;
    an_static_lock_drop(&g_opening);
    return e;
fail:
    g_log.on = 0;
    if (e->ctx) e->api.free(e->ctx);
    an_static_lock_drop(&g_opening);
    free(e);
    return NULL;
}

void an_llama_eyes_close(an_llama_eyes *e)
{
    if (!e) return;
    e->api.free(e->ctx);
    free(e);
}

int an_llama_eyes_width(const an_llama_eyes *e) { return e->width; }

void an_seen_free(an_seen *s)
{
    if (!s) return;
    free(s->tokens);
    free(s->rows);
    memset(s, 0, sizeof(*s));
}

int an_llama_see(an_llama_eyes *e, const unsigned char *file, size_t len, an_seen *out, char *err, size_t errlen)
{
    eyes_wrapper w = {NULL, NULL};
    void *chunks = NULL;
    size_t n = 0, n_tokens = 0, n_rows = 0, at = 0, row = 0;
    int rc = -1;
    if (out) memset(out, 0, sizeof(*out));
    if (!e || !file || !len || !out) return lfail(err, errlen, "a picture is needed", NULL, NULL);
    out->piecewise = 1;
    listen();
    w = e->api.bitmap_from_buf(e->ctx, file, len, false, e->api.init_opt_default());
    if (w.video) {
        e->api.video_free(w.video);
        lfail(err, errlen, "it is a video, and a picture is what can be looked at", NULL, NULL);
        goto done;
    }
    if (!w.bitmap) {
        lfail(err, errlen, "it is not a picture this llama.cpp can read%s%s", g_log.text[0] ? ": " : "", g_log.text);
        goto done;
    }
    if (e->api.bitmap_is_audio(w.bitmap)) {
        lfail(err, errlen, "it is sound, and a picture is what can be looked at", NULL, NULL);
        goto done;
    }
    chunks = e->api.chunks_init();
    eyes_text text = {e->marker, strlen(e->marker), false, true};
    const void *one = w.bitmap;
    if (!chunks || e->api.tokenize(e->ctx, chunks, &text, &one, 1) != 0) {
        lfail(err, errlen, "the picture could not be made ready for the model: %s", last_error(), NULL);
        goto done;
    }
    /* first how much there is, then the room for it */
    n = e->api.chunks_size(chunks);
    for (size_t i = 0; i < n; i++) {
        const void *c = e->api.chunks_get(chunks, i);
        int type = c ? e->api.chunk_type(c) : -1;
        size_t k = c ? e->api.chunk_n_tokens(c) : 0;
        if ((type != EYES_TEXT && type != EYES_IMAGE) || k < 1 || k > SEEN_MOST || n_tokens + k > SEEN_MOST) {
            lfail(err, errlen, "the picture comes as something this version does not know, or as more than 16384 rows", NULL, NULL);
            goto done;
        }
        n_tokens += k;
        if (type == EYES_IMAGE) n_rows += k;
    }
    if (!n_rows) {
        lfail(err, errlen, "the model made no rows of the picture", NULL, NULL);
        goto done;
    }
    out->tokens = (int32_t *)malloc(n_tokens * sizeof(int32_t));
    out->rows = (float *)malloc(n_rows * (size_t)e->width * sizeof(float));
    if (!out->tokens || !out->rows) {
        lfail(err, errlen, "out of memory", NULL, NULL);
        goto done;
    }
    for (size_t i = 0; i < n; i++) {
        const void *c = e->api.chunks_get(chunks, i);
        size_t k = e->api.chunk_n_tokens(c), k2 = 0;
        if (e->api.chunk_type(c) == EYES_TEXT) {
            const int32_t *t = e->api.chunk_tokens_text(c, &k2);
            for (size_t j = 0; t && j < k && j < k2; j++, at++) {
                if (t[j] < 0 || t[j] >= e->m->n_vocab) k2 = 0; /* and so it ends here */
                else out->tokens[at] = t[j];
            }
            if (!t || k2 != k) {
                lfail(err, errlen, "the picture comes with tokens the model does not know", NULL, NULL);
                goto done;
            }
            continue;
        }
        if (e->api.use_non_causal(e->ctx, c) || e->api.use_mrope(e->ctx) || e->api.chunk_n_pos(c) != (int32_t)k) out->piecewise = 0;
        const float *rows = e->api.encode_chunk(e->ctx, c) == 0 ? e->api.output_embd(e->ctx) : NULL;
        if (!rows) {
            lfail(err, errlen, "the picture could not be looked at: %s", last_error(), NULL);
            goto done;
        }
        for (size_t j = 0; j < k * (size_t)e->width; j++)
            if (!isfinite(rows[j])) {
                lfail(err, errlen, "looking at the picture gave something that is not a number", NULL, NULL);
                goto done;
            }
        memcpy(out->rows + row * (size_t)e->width, rows, k * (size_t)e->width * sizeof(float));
        for (size_t j = 0; j < k; j++) out->tokens[at++] = -(int32_t)(row++) - 1;
    }
    out->n = (int)n_tokens;
    out->n_rows = (int)n_rows;
    rc = 0;
done:
    g_log.on = 0;
    if (chunks) e->api.chunks_free(chunks);
    if (w.bitmap) e->api.bitmap_free(w.bitmap);
    if (rc != 0) an_seen_free(out);
    return rc;
}

int an_llama_eval_seen(void *session, const int32_t *tokens, int n, const float *rows, int n_rows, int width)
{
    llama_session *s = (llama_session *)session;
    if (!s || !tokens || n < 1 || n > s->m->ctx - s->pos || n_rows < 0 || (n_rows && !rows)) return -1;
    /* the library reads as many numbers of a row as the model takes, whatever it is given */
    if (n_rows && (!s->m->n_embd_inp || width < 1 || s->m->n_embd_inp(s->m->model) != width)) return -1;
    int vocab = s->m->n_vocab, most = LLAMA_BATCH;
    for (int i = 0; i < n; i++)
        if (tokens[i] < 0 || tokens[i] - vocab >= n_rows) return -1;
    float *part = (float *)malloc((size_t)most * (size_t)(width > 0 ? width : 1) * sizeof(float)); /* the library asks for memory it may write to */
    if (!part) return -1;
    int bad = 0;
    for (int i = 0; i < n && !bad;) {
        int j = i + 1;
        if (tokens[i] < vocab) {
            while (j < n && tokens[j] < vocab) j++;
            bad = llama_eval(s, tokens + i, j - i) != 0;
        } else {
            llama_batch b;
            while (j < n && tokens[j] >= vocab && j - i < most) j++;
            for (int k = i; k < j; k++)
                memcpy(part + (size_t)(k - i) * (size_t)width, rows + (size_t)(tokens[k] - vocab) * (size_t)width, (size_t)width * sizeof(float));
            memset(&b, 0, sizeof(b));
            b.n_tokens = j - i;
            b.embd = part;
            bad = s->m->api.decode(s->ctx, b) != 0;
            if (!bad) s->pos += j - i;
        }
        i = j;
    }
    free(part);
    return bad ? -1 : 0;
}

/* ---------- fine-tuning ------------------------------------------------- */

/* The functions beyond those above. The first few are only in builds that can
 * train an adapter. */
typedef struct {
    void *(*lora_training_init)(void *ctx, void *model, const void *params);
    bool (*lora_save_adapter)(const void *adapter, const char *path, const void *model);
    params_block (*opt_default_params)(void);
    void (*opt_init)(void *ctx, void *model, params_block params);
    void (*opt_epoch)(void *ctx, void *dataset, void *result_train, void *result_eval, int64_t n_train, void *cb_train,
                      void *cb_eval);
    void *(*get_memory)(const void *ctx);
    void (*memory_clear)(void *memory, bool data);
    void *(*dataset_init)(int type_data, int type_label, int64_t ne_data, int64_t ne_label, int64_t n, int64_t shard);
    void (*dataset_free)(void *dataset);
    void *(*dataset_data)(void *dataset);
    void *(*dataset_labels)(void *dataset);
    /* the two only for pairs */
    void *(*dataset_init_with_masks)(int type_data, int type_label, int type_mask, int64_t ne_data, int64_t ne_label,
                                     int64_t ne_mask, int64_t n, int64_t shard);
    void *(*dataset_masks)(void *dataset);
    void *(*result_init)(void);
    void (*result_free)(void *result);
    void (*result_reset)(void *result);
    void (*result_loss)(void *result, double *loss, double *uncertainty);
    void *(*get_data)(const void *tensor);
    const char *(*get_name)(const void *tensor);
} tune_api;

struct an_llama_tuner {
    an_llama_model *m;
    tune_api api;
    /* one that learns, and one used as any other session is, so that what is
     * checked is what a user will get. Both use the one adapter. */
    void *learn, *check;
    void *adapter, *dataset, *result, *unused;
    int32_t *data, *labels, *masks; /* inside the dataset; the last only for pairs */
    int32_t *pos, *one, **seq;
    int8_t *all;
    int piece, first_block;
    float rate;
    char out[1024], part[1040], why[340];
};

enum { GGML_TYPE_F32 = 0, GGML_TYPE_I32 = 26, FLASH_ATTN_AT = 52 };

/* AdamW, with the library's own defaults apart from the rate. The second half
 * is for another method, but has to be there. */
typedef struct {
    float rate, beta1, beta2, eps, decay;
    float sgd_rate, sgd_decay;
} optimizer_params;

static optimizer_params current_rate(void *user)
{
    const an_llama_tuner *t = (const an_llama_tuner *)user;
    optimizer_params p = {t->rate, 0.9f, 0.999f, 1e-8f, 0.0f, t->rate, 0.0f};
    return p;
}

/* Which numbers may change: those of the adapter, in the last blocks. */
static bool may_learn(const void *tensor, void *user)
{
    const an_llama_tuner *t = (const an_llama_tuner *)user;
    const char *name = t->api.get_name(tensor);
    int block = -1;
    return name && strstr(name, ".lora_") && sscanf(name, "blk.%d.", &block) == 1 && block >= t->first_block;
}

static int bind_tune_api(void *lib, tune_api *api, int pairs, const char **missing)
{
    if (pairs) {
        NEED(dataset_init_with_masks, "ggml_opt_dataset_init_with_masks");
        NEED(dataset_masks, "ggml_opt_dataset_masks");
    }
    NEED(lora_training_init, "llama_lora_training_init");
    NEED(lora_save_adapter, "llama_lora_save_adapter");
    NEED(opt_default_params, "llama_opt_default_params");
    NEED(opt_init, "llama_opt_init");
    NEED(opt_epoch, "llama_opt_epoch");
    NEED(get_memory, "llama_get_memory");
    NEED(memory_clear, "llama_memory_clear");
    NEED(dataset_init, "ggml_opt_dataset_init");
    NEED(dataset_free, "ggml_opt_dataset_free");
    NEED(dataset_data, "ggml_opt_dataset_data");
    NEED(dataset_labels, "ggml_opt_dataset_labels");
    NEED(result_init, "ggml_opt_result_init");
    NEED(result_free, "ggml_opt_result_free");
    NEED(result_reset, "ggml_opt_result_reset");
    NEED(result_loss, "ggml_opt_result_loss");
    NEED(get_data, "ggml_get_data");
    NEED(get_name, "ggml_get_name");
    return 0;
}

static const char *tune_why(void *user)
{
    an_llama_tuner *t = (an_llama_tuner *)user;
    return t->why;
}

/* The end of listening: 1, and what it was in t->why, if the library logged an error. */
static int heard(an_llama_tuner *t)
{
    g_log.on = 0;
    if (!g_log.text[0]) return 0;
    an_strlcpy(t->why, last_error(), sizeof(t->why));
    return 1;
}

static int tune_step(void *user, const int32_t *tokens, const int8_t *learn, double rate, double *loss)
{
    an_llama_tuner *t = (an_llama_tuner *)user;
    double unsure = 0;
    for (int i = 0; i <= t->piece; i++)
        if (tokens[i] < 0 || tokens[i] >= t->m->n_vocab) return -1; /* the library would stop the program */
    memcpy(t->data, tokens, (size_t)t->piece * sizeof(int32_t));
    memcpy(t->labels, tokens + 1, (size_t)t->piece * sizeof(int32_t));
    if (!learn != !t->masks) return -1; /* it would learn the wrong ones */
    for (int i = 0; learn && i < t->piece; i++) t->masks[i] = learn[i + 1] != 0;
    t->rate = (float)rate;
    if (!(t->rate > 0)) return -1;
    *loss = 0;
    listen();
    t->api.result_reset(t->result);
    t->api.opt_epoch(t->learn, t->dataset, t->result, t->unused, 1, NULL, NULL);
    t->api.result_loss(t->result, loss, &unsure);
    return heard(t) ? -1 : 0;
}

/* Worked out here from the scores the model gives, not asked of the part of
 * the library that trains. */
static int tune_loss(void *user, const int32_t *tokens, const int8_t *learn, int n, double *out)
{
    an_llama_tuner *t = (an_llama_tuner *)user;
    an_llama_model *m = t->m;
    llama_batch b;
    double sum = 0;
    int counted = 0;
    if (n < 2 || n > t->piece) return -1;
    for (int i = 0; i < n; i++)
        if (tokens[i] < 0 || tokens[i] >= m->n_vocab) return -1;
    memcpy(t->data, tokens, (size_t)n * sizeof(int32_t)); /* the library asks for memory it may write to */
    memset(&b, 0, sizeof(b));
    b.n_tokens = n;
    b.token = t->data;
    b.pos = t->pos;
    b.n_seq_id = t->one;
    b.seq_id = t->seq;
    b.logits = t->all;
    listen();
    t->api.memory_clear(t->api.get_memory(t->check), 1);
    int rc = m->api.decode(t->check, b);
    for (int i = 0; rc == 0 && i + 1 < n; i++) {
        if (learn && !learn[i + 1]) continue;
        const float *score = m->api.get_logits_ith(t->check, i);
        double top, total = 0;
        counted++;
        if (!score) {
            rc = -1;
            break;
        }
        top = score[0];
        for (int j = 1; j < m->n_vocab; j++)
            if (score[j] > top) top = score[j];
        for (int j = 0; j < m->n_vocab; j++) total += exp(score[j] - top);
        sum += log(total) + top - score[tokens[i + 1]];
    }
    *out = counted ? sum / counted : 0;
    return heard(t) || rc != 0 || !counted ? -1 : 0;
}

static int tune_save(void *user)
{
    an_llama_tuner *t = (an_llama_tuner *)user;
    listen();
    int ok = t->api.lora_save_adapter(t->adapter, t->part, t->m->model);
    if (!heard(t) && ok) { /* the library wrote it: on the disk before it takes the older one's place */
        FILE *f = an_fopen(t->part, "ab");
        ok = f && an_sync(f) == 0;
        if (f && fclose(f) != 0) ok = 0;
        if (!ok) an_strlcpy(t->why, "it could not be written to the disk", sizeof(t->why));
    } else ok = 0;
    if (!ok) {
        an_remove(t->part); /* half a file: it would hold the space and be in the next run's way */
        return -1;
    }
    if (an_replace(t->part, t->out) == 0) return 0;
    snprintf(t->why, sizeof(t->why), "it is in %.250s, which could not be renamed", t->part);
    return -1;
}

static int tune_contexts(an_llama_tuner *t, const an_llama_tune_opts *o, char *err, size_t errlen)
{
    an_llama_model *m = t->m;
    params_block cp = m->api.context_default_params(), op;
    struct {
        uint32_t parts; /* a bit for each kind of matrix; 0x7f = all seven of an ordinary block */
        int32_t rank;
        float alpha, dropout, spread;
        uint32_t seed;
    } lora = {0x7f, o->rank, 2.0f * (float)o->rank, 0.0f, 0.02f, o->seed};
    if (get_u32(&cp, FLASH_ATTN_AT) != UINT32_MAX)
        return lfail(err, errlen, "this llama.cpp arranges its settings in a way this version does not know", NULL, NULL);
    for (int i = 0; i < 3; i++) set_u32(&cp, 4 * (size_t)i, (uint32_t)t->piece); /* length, batch, micro-batch */
    t->check = m->api.init_from_model(m->model, cp);
    set_u32(&cp, FLASH_ATTN_AT, 0); /* a faster way to compute that cannot be learned through */
    t->learn = m->api.init_from_model(m->model, cp);
    if (!t->check || !t->learn) return lfail(err, errlen, "not enough memory to train this model: %s", last_error(), NULL);
    m->api.set_n_threads(t->check, m->threads, m->threads);
    m->api.set_n_threads(t->learn, m->threads, m->threads);
    /* The library passes that number on when it computes in the usual way, but
     * not when it trains. Without this it would train on four threads. */
    int32_t first = 0;
    llama_batch b;
    memset(&b, 0, sizeof(b));
    b.n_tokens = 1;
    b.token = &first;
    if (m->api.decode(t->learn, b) != 0)
        return lfail(err, errlen, "this model does not run: %s", last_error(), NULL);
    t->api.memory_clear(t->api.get_memory(t->learn), 1);

    t->adapter = t->api.lora_training_init(t->learn, m->model, &lora);
    float full = 1.0f;
    if (!t->adapter || m->api.set_adapters_lora(t->check, &t->adapter, 1, &full) != 0)
        return lfail(err, errlen, "cannot make an adapter for this model: %s", last_error(), NULL);

    /* length (0 = the context's), filter and its user, rate and its user, method (0 = AdamW) */
    bool (*filter)(const void *, void *) = may_learn;
    optimizer_params (*rate)(void *) = current_rate;
    void *self = t;
    op = t->api.opt_default_params();
    if (get_u32(&op, 0) != 0 || op.w[1] == 0 || op.w[2] != 0 || op.w[3] == 0 || op.w[4] != 0 || get_u32(&op, 40) != 0)
        return lfail(err, errlen, "this llama.cpp arranges its settings in a way this version does not know", NULL, NULL);
    memcpy(&op.w[1], &filter, 8);
    memcpy(&op.w[2], &self, 8);
    memcpy(&op.w[3], &rate, 8);
    memcpy(&op.w[4], &self, 8);
    if (o->pairs) {
        /* the second of three switches after the name of a file, all off */
        unsigned char *sw = (unsigned char *)op.w + 56;
        if (op.w[6] || sw[0] || sw[1] || sw[2])
            return lfail(err, errlen, "this llama.cpp arranges its settings in a way this version does not know", NULL, NULL);
        sw[1] = 1;
    }
    t->api.opt_init(t->learn, m->model, op);

    t->dataset = o->pairs ? t->api.dataset_init_with_masks(GGML_TYPE_I32, GGML_TYPE_I32, GGML_TYPE_I32, t->piece, t->piece, t->piece, 1, 1)
                          : t->api.dataset_init(GGML_TYPE_I32, GGML_TYPE_I32, t->piece, t->piece, 1, 1);
    t->result = t->api.result_init();
    t->unused = t->api.result_init();
    if (!t->dataset || !t->result || !t->unused) return lfail(err, errlen, "out of memory", NULL, NULL);
    t->data = (int32_t *)t->api.get_data(t->api.dataset_data(t->dataset));
    t->labels = (int32_t *)t->api.get_data(t->api.dataset_labels(t->dataset));
    if (o->pairs) t->masks = (int32_t *)t->api.get_data(t->api.dataset_masks(t->dataset));
    return t->data && t->labels && (t->masks || !o->pairs) ? 0 : lfail(err, errlen, "out of memory", NULL, NULL);
}

an_llama_tuner *an_llama_tune_open(const an_llama_opts *o, const an_llama_tune_opts *to, an_trainer *trainer, char *err,
                                   size_t errlen)
{
    const char *missing = NULL;
    if (!o || !to || !trainer || !to->out || to->rank < 1 || to->rank > 256 || to->blocks < 0 || o->ctx % 256 != 0) {
        lfail(err, errlen, "fine-tuning needs a rank from 1 to 256, and pieces of a multiple of 256 tokens", NULL, NULL);
        return NULL;
    }
    if (o->device && strcmp(o->device, "cpu") != 0) {
        lfail(err, errlen, "fine-tuning only runs on the CPU for now", NULL, NULL);
        return NULL;
    }
    an_llama_tuner *t = (an_llama_tuner *)calloc(1, sizeof(*t));
    if (!t || an_strlcpy(t->out, to->out, sizeof(t->out)) != 0) {
        lfail(err, errlen, t ? "the name of the adapter file is too long" : "out of memory", NULL, NULL);
        free(t);
        return NULL;
    }
    snprintf(t->part, sizeof(t->part), "%s.part", t->out);
    an_llama_opts mine = *o;
    mine.device = NULL;
    t->piece = mine.ctx = o->ctx ? o->ctx : 256;
    an_static_lock_take(&g_opening);
    t->m = open_locked(&mine, TO_TRAIN, err, errlen);
    int ok = t->m != NULL;
    if (ok && t->m->ctx != t->piece) {
        lfail(err, errlen, "the model cannot take pieces that long", NULL, NULL);
        ok = 0;
    }
    if (ok && (bind_tune_api(t->m->lib, &t->api, to->pairs, &missing) != 0 || bind_adapter_api(t->m->lib, &t->m->api, &missing) != 0)) {
        lfail(err, errlen, "%s cannot fine-tune, as it has no function %s; a release of QVAC Fabric can", o->library, missing);
        ok = 0;
    }
    if (ok) {
        size_t n = (size_t)t->piece;
        int blocks = t->m->api.model_n_layer(t->m->model);
        t->first_block = to->blocks > 0 && to->blocks < blocks ? blocks - to->blocks : 0;
        t->pos = (int32_t *)malloc(n * sizeof(*t->pos));
        t->one = (int32_t *)malloc(n * sizeof(*t->one));
        t->seq = (int32_t **)malloc(n * sizeof(*t->seq));
        t->all = (int8_t *)malloc(n);
        ok = t->pos && t->one && t->seq && t->all;
        if (!ok) lfail(err, errlen, "out of memory", NULL, NULL);
        static int32_t first_seq; /* 0 */
        for (size_t i = 0; ok && i < n; i++) t->pos[i] = (int32_t)i, t->one[i] = 1, t->seq[i] = &first_seq, t->all[i] = 1;
        listen();
        ok = ok && tune_contexts(t, to, err, errlen) == 0;
        g_log.on = 0;
    }
    an_static_lock_drop(&g_opening);
    if (!ok) {
        an_llama_tune_close(t);
        return NULL;
    }
    trainer->piece = t->piece;
    trainer->loss = tune_loss;
    trainer->step = tune_step;
    trainer->save = tune_save;
    trainer->why = tune_why;
    return t;
}

void *an_llama_tune_model(an_llama_tuner *t) { return t->m; }

void an_llama_tune_close(an_llama_tuner *t)
{
    if (!t) return;
    if (t->result) t->api.result_free(t->result);
    if (t->unused) t->api.result_free(t->unused);
    if (t->dataset) t->api.dataset_free(t->dataset);
    if (t->learn) t->m->api.free(t->learn);
    if (t->check) t->m->api.free(t->check);
    an_llama_close(t->m); /* and the adapter with it */
    free(t->pos);
    free(t->one);
    free(t->seq);
    free(t->all);
    free(t);
}
