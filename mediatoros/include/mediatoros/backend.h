/* mediatoros/backend.h - execution backends.
 *
 * A backend runs a model on one kind of device. The scheduler only needs
 * three things from it: start a session, feed tokens (a prefill chunk or a
 * single decode step), and read the next token. Every call is one
 * schedulable step, which is what makes preemption between steps possible.
 *
 * The reference backend below is a small decoder-only transformer in plain
 * C with random weights. It is there to exercise the whole stack and to
 * check the cost model against a real workload; its output is not language.
 * Real models run through llama.cpp, below. Other runtimes (ONNX Runtime,
 * vendor NPU SDKs) can plug in behind the same struct.
 */
#ifndef MEDIATOROS_BACKEND_H
#define MEDIATOROS_BACKEND_H

#include "mediatoros/plan.h"
#include "mediatoros/tune.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    const char *name;
    void *(*session_new)(void *model);
    void (*session_free)(void *session);
    /* Appends n tokens to the context. n > 1 is a prefill chunk, n == 1 a
     * decode step. Returns 0, or -1 on a bad token or a full context. */
    int (*eval)(void *session, const int32_t *tokens, int n);
    /* Greedy choice of the next token given everything evaluated so far. */
    int (*next_token)(void *session);
    int (*vocab)(const void *model); /* token ids run from 0 to this minus 1 */
    int (*ctx)(const void *model);   /* most tokens one session can hold */
    void (*describe)(const void *model, an_model *out); /* for the cost model */
    /* Text. All NULL for a model that has none. */
    int (*tokenize)(const void *model, const char *text, size_t len, int32_t *out, int max); /* how many, or -1 */
    int (*piece)(const void *model, int32_t token, char *out, size_t max); /* bytes, not always whole characters; or -1 */
    int (*is_end)(const void *model, int32_t token); /* the model has finished its text */
} an_backend;

typedef struct {
    double prefill_s; /* time to first token */
    double decode_s;  /* time for the remaining n_out - 1 tokens */
    int n_out;        /* tokens written; fewer than asked for if the text ended */
} an_gen_timing;

/* Runs one request end to end: prefill in chunks, then greedy decoding.
 * Writes up to n_out tokens to out, the last one being the end mark if the
 * model stopped by itself. Returns 0 on success. */
int an_generate(const an_backend *b, void *model, const int32_t *prompt, int n_prompt, int n_out, int chunk,
                int32_t *out, an_gen_timing *timing);

/* ---------- reference CPU backend ------------------------------------ */

#define AN_REF_MAX_CHUNK 64

typedef struct {
    int vocab, d_model, n_layers, n_heads, ctx;
} an_ref_cfg;

typedef struct an_ref_model an_ref_model;
typedef struct an_ref_session an_ref_session;

an_ref_model *an_ref_model_create(const an_ref_cfg *cfg, uint64_t seed, char *err, size_t errlen);
void an_ref_model_free(an_ref_model *m);
const an_ref_cfg *an_ref_model_cfg(const an_ref_model *m);
/* Descriptor for the cost model: the weights multiplied on every token. */
void an_ref_model_describe(const an_ref_model *m, an_model *out);

an_ref_session *an_ref_session_create(const an_ref_model *m);
void an_ref_session_free(an_ref_session *s);
void an_ref_session_reset(an_ref_session *s);
int an_ref_eval(an_ref_session *s, const int32_t *tokens, int n);
int an_ref_position(const an_ref_session *s);
const float *an_ref_logits(const an_ref_session *s); /* vocab entries, for the last token */
int an_ref_argmax(const an_ref_session *s);

extern const an_backend AN_BACKEND_REF;

/* ---------- llama.cpp ------------------------------------------------- */

typedef struct an_llama_model an_llama_model;

typedef struct {
    const char *library; /* llama.dll, libllama.so or libllama.dylib from a llama.cpp release */
    const char *gguf;    /* model file */
    const char *adapter; /* what fine-tuning made for that model, or NULL */
    const char *device;  /* what llama.cpp calls it, such as "Vulkan0"; NULL or "cpu" uses no GPU */
    int ctx;             /* longest session in tokens; 0 = 4096, or what the model can do if less */
    int threads;         /* 0 = half of the CPU's threads */
} an_llama_opts;

/* Opens the library, which then stays loaded, and a model. The library is
 * code that runs with this program's rights: only pass one you trust. */
an_llama_model *an_llama_open(const an_llama_opts *o, char *err, size_t errlen);
/* The same with the model's vocabulary alone, which takes next to no memory:
 * it turns text into tokens (AN_BACKEND_LLAMA's tokenize and piece, and
 * an_llama_chat), and no session can be made of it. For a training engine
 * that reads the weights itself. The adapter and the device are not looked at. */
an_llama_model *an_llama_open_words(const an_llama_opts *o, char *err, size_t errlen);
void an_llama_close(an_llama_model *m); /* after its sessions */

extern const an_backend AN_BACKEND_LLAMA;

/* One turn of a conversation. */
typedef struct {
    const char *role; /* "system", "user" or "assistant" */
    const char *text;
} an_turn;

/* A conversation as tokens, in the model's own format; m is an
 * an_llama_model. If the last turn is not the assistant's, the start of its
 * answer is added. learn (may be NULL) is set to 1 for the tokens the assistant
 * is to say, with the mark that ends them. Nothing in a text is taken for such
 * a mark. Returns how many tokens, or -1 with a message. */
int an_llama_chat(void *m, const an_turn *turns, int n, int32_t *out, int8_t *learn, int max, char *err, size_t errlen);

/* Fine-tuning by a small adapter (LoRA) next to the unchanged model. Needs a
 * library that can: llama.cpp itself cannot yet, its fork QVAC Fabric can.
 * On the CPU only, as a step that takes seconds can make a system reset its
 * GPU. */
typedef struct an_llama_tuner an_llama_tuner;

typedef struct {
    int rank;       /* size of the adapter, 1 to 256 */
    int pairs;      /* 1 = its steps are told which tokens to learn, 0 = all of them */
    int blocks;     /* teach only the last so many blocks of the model; 0 = all */
    uint32_t seed;  /* of the numbers the adapter starts from */
    const char *out; /* where save puts it, by way of a file with ".part" added */
} an_llama_tune_opts;

/* o->ctx is the length of a step's piece of text: a multiple of 256, 0 = 256.
 * Fills in the trainer, whose functions take the tuner. */
an_llama_tuner *an_llama_tune_open(const an_llama_opts *o, const an_llama_tune_opts *t, an_trainer *trainer, char *err,
                                   size_t errlen);
void *an_llama_tune_model(an_llama_tuner *t); /* for AN_BACKEND_LLAMA, to turn text into tokens */
void an_llama_tune_close(an_llama_tuner *t);

#ifdef __cplusplus
}
#endif
#endif
