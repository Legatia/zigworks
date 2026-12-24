/* MediatorOS's own engine for fine-tuning: it reads the model file itself and
 * does the arithmetic of a training step itself, on the processor. What it
 * learns is an adapter (LoRA), written in the form llama.cpp loads.
 *
 * It computes with the weights as the file stores them, unpacked a few rows
 * at a time, and keeps only what a step needs to find its way back. It knows
 * these kinds of model, by the name the file gives itself (the note
 * general.architecture), each built as llama.cpp builds it:
 *
 *   qwen3     Qwen3
 *   qwen2     Qwen2 and Qwen2.5, and what was made from them
 *   llama     Llama 2 and 3, Mistral, SmolLM2, TinyLlama and others that
 *             call themselves so
 *   smollm3   SmolLM3
 *   gemma3    Gemma 3, the text part
 *
 * with weights stored as F32, F16, BF16, Q8_0, Q6_K, Q5_K, Q5_1, Q5_0, Q4_K,
 * Q4_1, Q4_0, Q3_K or Q2_K, also mixed in one file, as most files are. It
 * refuses every other kind, and a file of one of these kinds that has a part
 * it does not know, or a note about attention or about the places of tokens
 * (NAME.attention.* and NAME.rope.*) that it does not read, rather than guess
 * at how the model is built: a model trained with the wrong arithmetic learns
 * nothing, and says nothing. Other notes it leaves alone.
 *
 * Text is not its business: tokens come from whoever calls it. */
#ifndef MEDIATOROS_TRAIN_H
#define MEDIATOROS_TRAIN_H

#include "mediatoros/tune.h"

#include <stddef.h>
#include <stdint.h>

typedef struct {
    const char *gguf; /* the model */
    const char *out;  /* where the adapter is written; NULL when nothing is to be kept */
    int piece;        /* tokens in a training step; 0 = 256 */
    int threads;      /* 0 = one for every two the system shows */
    int rank;         /* of the adapter, 1 to 256 */
    int blocks;       /* only this many of the last blocks learn; 0 = all */
    uint32_t seed;
} an_train_opts;

typedef struct an_train an_train;

/* Fills in *trainer, to be used with the an_train as its first argument.
 * Returns NULL with a message in err. Where the model is one that this engine
 * does not know and another might, the message has these words in it. */
#define AN_TRAIN_NOT_THIS_ENGINE "this engine"
an_train *an_train_open(const an_train_opts *o, an_trainer *trainer, char *err, size_t errlen);
void an_train_close(an_train *t);

int an_train_vocab(const an_train *t); /* how many tokens the model knows */
int an_train_width(const an_train *t); /* how many numbers the model makes of a token */

/* Rows that stand in for tokens, as those of a picture do that another model
 * has looked at: n of them, each an_train_width() numbers. In what is given
 * to loss, step and scores from then on, token an_train_vocab() + k means
 * row k. A row is taken as it is, and is never something to learn: the model
 * has a score for every token and none for a row. The rows are not copied.
 * They must last until others are given, or none (NULL, 0). */
void an_train_rows(an_train *t, const float *rows, int n);

/* What the model expects after each of the tokens from..from+count-1 of
 * tokens[0..n): a score for every token it knows, an_train_vocab() of them
 * for each place. Returns 0 or -1. */
int an_train_scores(an_train *t, const int32_t *tokens, int n, int from, int count, float *out);

/* For tests. The numbers that learn, in one row; and for the same row, how
 * much the loss on these tokens grows when each of them does. */
float *an_train_numbers(an_train *t, size_t *n);
const float *an_train_slope(an_train *t, const int32_t *tokens, const int8_t *learn, int n, double *loss);

#endif
