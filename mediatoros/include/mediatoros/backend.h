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

#include "mediatoros/pick.h"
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
/* The same with the model's sizes as well, for the part that looks at pictures
 * (an_llama_eyes_open), which has to know how wide the model's rows are and
 * whether its file fits the model. llama.cpp reads a model's sizes only when
 * it loads the model in full, so that is what this does, on the CPU: the file
 * is mapped and not copied. No session can be made of it either. */
an_llama_model *an_llama_open_sizes(const an_llama_opts *o, char *err, size_t errlen);
void an_llama_close(an_llama_model *m); /* after its sessions */

/* How the sessions made of m from now on choose the next token: with chance,
 * by the rules of pick.h, each session with draws of its own from the same
 * seed. NULL: the most likely token every time, as a model starts out. -1 and
 * a message if a setting is out of its range. */
int an_llama_pick(an_llama_model *m, const an_pick_opts *o, char *err, size_t errlen);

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

/* The part of a model that looks at pictures: a file of its own (llama.cpp
 * calls it the mmproj) that belongs to the model m, read by the library that
 * llama.cpp has for this (mtmd, beside the first one). It turns a picture
 * into rows of numbers, which the model takes in place of tokens. Pictures
 * are looked at on the CPU. m has to be opened with its sizes
 * (an_llama_open_sizes, or an_llama_open): one opened for its words alone is
 * refused. It has to stay open for as long as this is. */
typedef struct an_llama_eyes an_llama_eyes;
an_llama_eyes *an_llama_eyes_open(an_llama_model *m, const char *mmproj, int threads, char *err, size_t errlen);
void an_llama_eyes_close(an_llama_eyes *e);
int an_llama_eyes_width(const an_llama_eyes *e); /* numbers in a row */

/* A picture as the model is given it: rows, and for some models tokens
 * around or between them. */
typedef struct {
    int32_t *tokens; /* n of them; one below 0 stands for a row: -1 for the first of rows, -2 for the second */
    int n;
    float *rows; /* n_rows of them, each an_llama_eyes_width() numbers */
    int n_rows;
    /* 1: the model reads the rows one after the other, each at a place of its own, as it reads tokens.
     * 0: it reads them all at once, or places them in two directions, which this program cannot do */
    int piecewise;
} an_seen;

/* Looks at a picture: file is what a file of it holds (JPEG, PNG and what
 * else the library reads), len bytes. Returns 0 and fills *out, to be freed
 * with an_seen_free; or -1 with a message. */
int an_llama_see(an_llama_eyes *e, const unsigned char *file, size_t len, an_seen *out, char *err, size_t errlen);
void an_seen_free(an_seen *s);

/* As an_llama_chat, with a picture in front of what the user says first. Row
 * k of the picture comes out as the token (how many tokens the model knows) +
 * first_row + k, which is how mediatoros/train.h takes rows. */
/* Roles of a text that is taken as it stands, without the chat format of the
 * model: what is given, and what is to be written after it, which is what is
 * learned. Marks of the model in them, such as <|im_end|>, are read as
 * marks. A conversation is either one "given" and then at most one "wanted",
 * or it has none of them. */
#define AN_ROLE_GIVEN "given"
#define AN_ROLE_WANTED "wanted"

/* The token that a mark of the model is, such as <|im_end|>, or -1 if the
 * model does not have it as one token. */
int an_llama_mark(void *model, const char *mark);
/* The text of a token as the backend's piece() gives it, but with a mark of
 * the model written out too, which piece() leaves out. */
int an_llama_piece_marks(void *model, int32_t token, char *out, size_t max);

int an_llama_chat_seen(void *m, const an_turn *turns, int n, const an_seen *seen, int first_row, int32_t *out, int8_t *learn, int max, char *err,
                       size_t errlen);

/* As the eval of AN_BACKEND_LLAMA, for tokens of which some stand for rows in
 * that way: row k of rows is (how many tokens the model knows) + k, and has
 * width numbers, which has to be how many the model takes. */
int an_llama_eval_seen(void *session, const int32_t *tokens, int n, const float *rows, int n_rows, int width);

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
