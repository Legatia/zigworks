/* Internal: a file of questions and answers to train on, one JSON object per
 * line, in one of two forms:
 *
 *   {"question": "...", "answer": "..."}      and "system": "..." if wanted
 *   {"messages": [{"role": "user", "content": "..."},
 *                 {"role": "assistant", "content": "..."}]}
 *
 * The second may have a "system" message first and may go on for several
 * turns. What is not understood is refused, with the number of the line: a
 * misspelled key would otherwise be left out of the training unnoticed. */
#ifndef MEDIATOROS_PAIRS_H
#define MEDIATOROS_PAIRS_H

#include "mediatoros/backend.h"
#include "mediatoros/json.h"

#define AN_PAIR_TURNS 64

typedef struct {
    int n;           /* pairs */
    int32_t *tokens; /* of all of them */
    int8_t *learn;
    int *start; /* n + 1, as in an_tune_data */
    int *line;  /* where in the text each begins, */
    int *len;   /* and how long it is */
    int *number; /* the number of that line, from 1 */
} an_pairs;

/* an_llama_chat, or a stand-in in the tests */
typedef int (*an_pairs_chat)(void *model, const an_turn *turns, int n, int32_t *out, int8_t *learn, int max, char *err,
                             size_t errlen);

/* Returns 0, or -1 with a message. piece is the most tokens a pair may have. */
int an_pairs_read(const char *text, size_t len, int piece, an_pairs_chat chat, void *model, an_pairs *out, char *err,
                  size_t errlen);
void an_pairs_free(an_pairs *p);

/* One line: its turns point into the document, which the caller frees. Returns
 * how many turns, or -1 with a message. */
int an_pairs_line(const char *line, size_t len, an_turn turns[AN_PAIR_TURNS], an_jdoc **doc, char *err, size_t errlen);

#endif
