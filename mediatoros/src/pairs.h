/* Internal: a file of questions and answers to train on, one JSON object per
 * line, in one of three forms:
 *
 *   {"question": "...", "answer": "..."}      and "system": "..." if wanted
 *   {"messages": [{"role": "user", "content": "..."},
 *                 {"role": "assistant", "content": "..."}]}
 *   {"prompt": "...", "completion": "..."}
 *
 * The second may have a "system" message first and may go on for several
 * turns. Either of the two may have "picture": "FILE" beside it, for a
 * question about a picture. The third is a text as it stands, for a model
 * that is not made for chat: the chat format of the model is not put around
 * it, marks of the model in it (such as <|im_end|>) are read as marks, and
 * the completion is what is learned. What is not understood is refused, with the number of the line: a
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

/* Turns the turns of a line into tokens as an_llama_chat does. picture is
 * what the line names as its picture, or NULL. */
typedef int (*an_pairs_chat)(void *model, const an_turn *turns, int n, const char *picture, int32_t *out, int8_t *learn, int max, char *err,
                             size_t errlen);

/* Returns 0, or -1 with a message. piece is the most tokens a pair may have. */
int an_pairs_read(const char *text, size_t len, int piece, an_pairs_chat chat, void *model, an_pairs *out, char *err,
                  size_t errlen);
void an_pairs_free(an_pairs *p);

/* One line: its turns point into the document, which the caller frees. Returns
 * how many turns, or -1 with a message. */
int an_pairs_line(const char *line, size_t len, an_turn turns[AN_PAIR_TURNS], an_jdoc **doc, char *err, size_t errlen);
/* 1 if an object has only keys of those listed, each with a space before
 * and after it, and none twice; else 0 with a message. */
int an_json_keys_ok(const an_json *obj, const char *allowed, char *err, size_t errlen);
/* The picture a line names, in that document; NULL if it names none. */
const char *an_pairs_picture(const an_jdoc *doc);

#endif
