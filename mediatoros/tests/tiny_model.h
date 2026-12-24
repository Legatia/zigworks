/* A model small enough to check by brute force, written out as a file in the
 * GGUF format: a few blocks of any kind the training engine knows, with
 * numbers by chance that are the same in every file. For the tests of the
 * engine, and for the helper that makes one for the checks of the command.
 *
 * The file says "no_vocab" for its tokens, which is enough for llama.cpp to
 * load it too: so the engine and llama.cpp can be held against each other on
 * the same file, kind by kind. */
#ifndef MEDIATOROS_TINY_MODEL_H
#define MEDIATOROS_TINY_MODEL_H

#include "../src/gguf.h"

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { LAYERS = 2, SOME_LAYERS = 4, MOST_LAYERS = 8, D = 32, FF = 64, HEADS = 4, KV = 2, HD = 8, VOCAB = 40 };

/* What the file says of itself, where a program might assume something else. */
#define TINY_EPS 0.02
#define TINY_BASE 500.0        /* how fast places turn */
#define TINY_BASE_NARROW 90.0  /* the same in blocks with a window */

static uint32_t g_seed = 99;
static float rnd(void) /* -1..1 */
{
    g_seed = g_seed * 1664525u + 1013904223u;
    return (float)(g_seed >> 8) / 8388608.0f - 1.0f;
}

typedef struct {
    unsigned char *p;
    size_t n, room;
} bytes;

static void put(bytes *b, const void *p, size_t n)
{
    if (b->n + n > b->room) {
        b->room = (b->n + n) * 2;
        b->p = (unsigned char *)realloc(b->p, b->room);
    }
    memcpy(b->p + b->n, p, n);
    b->n += n;
}

static void put_u32(bytes *b, uint32_t v) { put(b, &v, 4); }
static void put_u64(bytes *b, uint64_t v) { put(b, &v, 8); }
static void put_str(bytes *b, const char *s) { put_u64(b, strlen(s)), put(b, s, strlen(s)); }
static void pad(bytes *b)
{
    while (b->n % 32) put(b, "", 1);
}

/* How the kinds differ, as this file's author read it in llama.cpp. The
 * engine has a table of its own; the two are to agree. */
typedef struct {
    const char *name;
    int halves;  /* places turn numbers half a head apart; without, neighbours */
    int qk_norm; /* blk.N.attn_q_norm and attn_k_norm */
    int after;   /* blk.N.post_attention_norm and post_ffw_norm */
    int gelu;    /* in the middle; without, silu */
    int scaled;  /* a token's numbers times the root of how many */
    int rest;    /* every so-many-th block marks no places */
    int bias;    /* something is added to what Q, K and V give */
    int factors; /* rope_freqs.weight */
} tiny_kind;

static const tiny_kind TINY_KINDS[5] = {
    {"qwen3", 1, 1, 0, 0, 0, 0, 0, 0},  {"qwen2", 1, 0, 0, 0, 0, 0, 1, 0},  {"llama", 0, 0, 0, 0, 0, 0, 0, 1},
    {"smollm3", 0, 0, 0, 0, 0, 4, 0, 0}, {"gemma3", 1, 1, 1, 1, 1, 0, 0, 0},
};

/* The model to write, and what may be wrong with it, to see that it is refused. */
typedef struct {
    uint32_t type;       /* how matrices are stored: AN_GGUF_F32 or AN_GGUF_Q4_0 */
    const char *arch;    /* NULL = qwen3; a name that is none of the five is built as qwen3 */
    const char *without; /* a part to leave out */
    const char *odd;     /* a matrix stored as a kind nobody here reads */
    const char *wide;    /* one with a row too long by 32 */
    const char *extra;   /* a note to add, with the text "yarn" */
    int context;         /* 0 = 64 */
    int cut;             /* bytes to leave off the end */
    int no_head;         /* leave out output.weight: the table of tokens is used */
    int vocab;           /* 0 = VOCAB */
    int layers;          /* 0 = LAYERS; MOST_LAYERS at most */
    int window;          /* blocks 0, 2, .. look back this many tokens; 0 = all look at everything. Below 0: as
                            many as that without the sign, and the file does not say which blocks, which
                            then means five of every six */
    int no_factors;      /* leave out rope_freqs.weight where the kind may have it */
    const char *also;    /* one more part, which no kind has */
    float cap;           /* a note that the scores are capped at this */
    int ones;            /* every part says it has four dimensions, the last ones of 1: as llama.cpp's tool for
                            storing a model another way writes them */
    const char *count;   /* a note to add that is a number, or one the model has anyway, with another number: */
    double count_is;     /* this one, written as a whole number where it is one */
} model;

static const tiny_kind *tiny_kind_of(const model *m)
{
    for (int i = 0; m->arch && i < 5; i++)
        if (strcmp(m->arch, TINY_KINDS[i].name) == 0) return &TINY_KINDS[i];
    return &TINY_KINDS[0];
}

static int tiny_layers(const model *m) { return m->layers ? m->layers : LAYERS; }

/* How far block l looks back; 0 = at everything. */
static int tiny_window(const model *m, int l)
{
    if (m->window > 0) return l % 2 == 0 ? m->window : 0;
    return m->window < 0 && l % 6 < 5 ? -m->window : 0;
}

/* By how much each turn of the kind "llama" is slowed, when the file says so. */
static const float TINY_FACTORS[HD / 2] = {1.0f, 1.25f, 2.5f, 4.0f};

static uint16_t to_half(float v) /* a positive, ordinary number */
{
    int e;
    float m = frexpf(v, &e); /* v = m * 2^e, m in [0.5, 1) */
    uint32_t frac = (uint32_t)((m * 2 - 1) * 1024 + 0.5f);
    return (uint16_t)(((uint32_t)(e - 1 + 15) << 10) + frac);
}

typedef struct {
    bytes list, data;
    int count;
    const model *m;
} parts;

static int left_out(const parts *p, const char *name) { return p->m->without && strcmp(name, p->m->without) == 0; }

static void matrix(parts *p, const char *name, int in, int out)
{
    const model *m = p->m;
    uint32_t type = m->odd && strcmp(name, m->odd) == 0 ? 16 : m->type;
    if (left_out(p, name)) return;
    if (m->wide && strcmp(name, m->wide) == 0) in += 32;
    put_str(&p->list, name);
    put_u32(&p->list, m->ones ? 4 : 2);
    put_u64(&p->list, (uint64_t)in);
    put_u64(&p->list, (uint64_t)out);
    if (m->ones) put_u64(&p->list, 1), put_u64(&p->list, 1);
    put_u32(&p->list, type);
    put_u64(&p->list, p->data.n);
    p->count++;
    /* always the same numbers, whatever the kind: as 4-bit ones would be */
    float scale = 0.6f / sqrtf((float)in) / 4.6f;
    for (int r = 0; r < out; r++)
        for (int i = 0; i < in; i += 32) {
            uint16_t h = to_half(scale * (1.0f + 0.3f * rnd()));
            unsigned char q[16];
            float d = ldexpf((float)(1024 + (h & 1023)), ((h >> 10) & 31) - 25), v[32];
            for (int j = 0; j < 16; j++) {
                rnd();
                q[j] = (unsigned char)(g_seed >> 16);
                v[j] = (float)((q[j] & 15) - 8) * d;
                v[j + 16] = (float)((q[j] >> 4) - 8) * d;
            }
            if (type == AN_GGUF_Q4_0) put(&p->data, &h, 2), put(&p->data, q, 16);
            else put(&p->data, v, sizeof(v)); /* an unknown kind gets something of some length */
        }
    pad(&p->data);
}

/* A row of plain numbers: around `middle`, by `spread` to either side. */
static void row(parts *p, const char *name, int n, float middle, float spread)
{
    if (left_out(p, name)) return;
    put_str(&p->list, name);
    put_u32(&p->list, p->m->ones ? 4 : 1);
    put_u64(&p->list, (uint64_t)n);
    for (int i = 0; p->m->ones && i < 3; i++) put_u64(&p->list, 1);
    put_u32(&p->list, AN_GGUF_F32);
    put_u64(&p->list, p->data.n);
    p->count++;
    for (int i = 0; i < n; i++) {
        float v = middle + spread * rnd();
        put(&p->data, &v, 4);
    }
    pad(&p->data);
}

typedef struct {
    bytes b;
    int count;
    char key[128];
    const char *arch;
    const char *instead; /* a note that is left out here, as it is written with another number later */
} notes;

static const char *of_kind(notes *n, const char *what)
{
    snprintf(n->key, sizeof(n->key), "%s.%s", n->arch, what);
    return n->key;
}

static int given_later(const notes *n, const char *key) { return n->instead && strcmp(key, n->instead) == 0; }
static void note_number(notes *n, const char *key, uint32_t v)
{
    if (!given_later(n, key)) put_str(&n->b, key), put_u32(&n->b, 4), put_u32(&n->b, v), n->count++;
}
static void note_float(notes *n, const char *key, float v)
{
    if (!given_later(n, key)) put_str(&n->b, key), put_u32(&n->b, 6), put(&n->b, &v, 4), n->count++;
}
static void note_text(notes *n, const char *key, const char *v) { put_str(&n->b, key), put_u32(&n->b, 8), put_str(&n->b, v), n->count++; }

static int write_model(const char *path, const model *m)
{
    const tiny_kind *kind = tiny_kind_of(m);
    notes n = {{0}, 0, "", m->arch ? m->arch : "qwen3", m->count};
    parts p = {{0}, {0}, 0, m};
    bytes all = {0};
    int vocab = m->vocab ? m->vocab : VOCAB, layers = tiny_layers(m);
    char name[96];
    uint32_t some[3] = {1, 2, 3};
    g_seed = 4242; /* the same numbers in every file */
    note_text(&n, "general.architecture", n.arch);
    note_number(&n, of_kind(&n, "block_count"), (uint32_t)layers);
    note_number(&n, of_kind(&n, "context_length"), m->context ? (uint32_t)m->context : 64);
    note_number(&n, of_kind(&n, "embedding_length"), D);
    note_number(&n, of_kind(&n, "feed_forward_length"), FF);
    note_number(&n, of_kind(&n, "attention.head_count"), HEADS);
    note_number(&n, of_kind(&n, "attention.head_count_kv"), KV);
    note_number(&n, of_kind(&n, "attention.key_length"), HD);
    note_number(&n, of_kind(&n, "attention.value_length"), HD);
    note_float(&n, of_kind(&n, "attention.layer_norm_rms_epsilon"), (float)TINY_EPS);
    note_float(&n, of_kind(&n, "rope.freq_base"), (float)TINY_BASE);
    if (m->window) {
        note_number(&n, of_kind(&n, "attention.sliding_window"), (uint32_t)abs(m->window));
        if (m->window > 0) note_number(&n, of_kind(&n, "attention.sliding_window_pattern"), 2);
        note_float(&n, of_kind(&n, "rope.freq_base_swa"), (float)TINY_BASE_NARROW);
    }
    if (m->cap != 0) note_float(&n, of_kind(&n, "final_logit_softcapping"), m->cap);
    /* the tokens have no text: a program that wants words is told how many there are */
    note_text(&n, "tokenizer.ggml.model", "no_vocab");
    note_number(&n, of_kind(&n, "vocab_size"), (uint32_t)vocab);
    /* a list of numbers and a list of texts, to be stepped over */
    put_str(&n.b, "some.numbers"), put_u32(&n.b, 9), put_u32(&n.b, 4), put_u64(&n.b, 3), put(&n.b, some, 12), n.count++;
    put_str(&n.b, "some.texts"), put_u32(&n.b, 9), put_u32(&n.b, 8), put_u64(&n.b, 2), put_str(&n.b, "a"), put_str(&n.b, ""), n.count++;
    if (m->extra) note_text(&n, m->extra, "yarn");
    n.instead = NULL;
    if (m->count && m->count_is == floor(m->count_is)) note_number(&n, m->count, (uint32_t)m->count_is);
    else if (m->count) note_float(&n, m->count, (float)m->count_is);

    if (!m->no_head) matrix(&p, "output.weight", D, vocab);
    row(&p, "output_norm.weight", D, 1.0f, 0.3f);
    matrix(&p, "token_embd.weight", D, vocab);
    if (kind->factors && !m->no_factors && !left_out(&p, "rope_freqs.weight")) {
        put_str(&p.list, "rope_freqs.weight"), put_u32(&p.list, 1), put_u64(&p.list, HD / 2), put_u32(&p.list, AN_GGUF_F32);
        put_u64(&p.list, p.data.n), p.count++;
        put(&p.data, TINY_FACTORS, sizeof(TINY_FACTORS)), pad(&p.data);
    }
    if (m->also) row(&p, m->also, 8, 0.0f, 1.0f);
    for (int l = 0; l < layers; l++) {
        static const char *const kinds[7] = {"attn_q", "attn_k", "attn_v", "attn_output", "ffn_gate", "ffn_up", "ffn_down"};
        const int in[7] = {D, D, D, HEADS * HD, D, D, FF}, out[7] = {HEADS * HD, KV * HD, KV * HD, D, FF, FF, D};
        static const char *const norms[6] = {"attn_norm", "attn_q_norm", "attn_k_norm", "ffn_norm", "post_attention_norm", "post_ffw_norm"};
        for (int k = 0; k < 7; k++) {
            snprintf(name, sizeof(name), "blk.%d.%s.weight", l, kinds[k]);
            matrix(&p, name, in[k], out[k]);
            if (k < 3 && kind->bias) {
                snprintf(name, sizeof(name), "blk.%d.%s.bias", l, kinds[k]);
                row(&p, name, out[k], 0.0f, 0.5f);
            }
        }
        for (int k = 0; k < 6; k++) {
            if ((k == 1 || k == 2) && !kind->qk_norm) continue;
            if (k >= 4 && !kind->after) continue;
            snprintf(name, sizeof(name), "blk.%d.%s.weight", l, norms[k]);
            row(&p, name, k == 1 || k == 2 ? HD : D, 1.0f, 0.3f);
        }
    }
    put(&all, "GGUF", 4), put_u32(&all, 3), put_u64(&all, (uint64_t)p.count), put_u64(&all, (uint64_t)n.count);
    put(&all, n.b.p, n.b.n), put(&all, p.list.p, p.list.n);
    pad(&all);
    put(&all, p.data.p, p.data.n);
    FILE *f = (size_t)m->cut < all.n ? fopen(path, "wb") : NULL;
    int ok = f && fwrite(all.p, 1, all.n - (size_t)m->cut, f) == all.n - (size_t)m->cut;
    if (f) fclose(f);
    free(n.b.p), free(p.list.p), free(p.data.p), free(all.p);
    return ok ? 0 : -1;
}

#endif
