/* Internal: reads a model file in the GGUF format without copying it, and
 * writes an adapter in the same format. The format is llama.cpp's; its own
 * description is at the top of ggml/include/gguf.h there. A file may come from
 * anywhere, so nothing in it is believed before it is checked: every length
 * is held against the size of the file. */
#ifndef MEDIATOROS_GGUF_H
#define MEDIATOROS_GGUF_H

#include <stddef.h>
#include <stdint.h>

/* How the numbers of a matrix are stored. These are the kinds this program
 * can compute with; a file may hold others, whose data is then NULL. The
 * numbers are ggml's. */
enum {
    AN_GGUF_F32 = 0,
    AN_GGUF_F16 = 1,
    AN_GGUF_Q4_0 = 2,
    AN_GGUF_Q4_1 = 3,
    AN_GGUF_Q5_0 = 6,
    AN_GGUF_Q5_1 = 7,
    AN_GGUF_Q8_0 = 8,
    AN_GGUF_Q2_K = 10,
    AN_GGUF_Q3_K = 11,
    AN_GGUF_Q4_K = 12,
    AN_GGUF_Q5_K = 13,
    AN_GGUF_Q6_K = 14,
    AN_GGUF_BF16 = 30
};
/* The names people know them by, for messages. */
#define AN_GGUF_KINDS "F32, F16, BF16, Q8_0, Q6_K, Q5_K, Q5_1, Q5_0, Q4_K, Q4_1, Q4_0, Q3_K and Q2_K"

typedef struct {
    const char *name;
    int n_dims;
    uint64_t dim[4]; /* dim[0] numbers make a row; the others count rows */
    uint32_t type;
    const unsigned char *data; /* in the file as mapped; NULL for a kind not listed above */
    uint64_t bytes;
} an_gguf_tensor;

typedef struct an_gguf an_gguf;

/* Returns NULL with a message in err. The file stays mapped until the close. */
an_gguf *an_gguf_open(const char *path, char *err, size_t errlen);
void an_gguf_close(an_gguf *g);

int an_gguf_count(const an_gguf *g);
const an_gguf_tensor *an_gguf_at(const an_gguf *g, int i);
const an_gguf_tensor *an_gguf_find(const an_gguf *g, const char *name);

/* A text or a number from the notes at the start of the file. Returns 0, or
 * -1 when it is not there, is of another kind, or does not fit. */
int an_gguf_text(const an_gguf *g, const char *key, char *out, size_t max);
int an_gguf_number(const an_gguf *g, const char *key, double *out);
/* Whether there is a note of that name at all, of whatever kind. */
int an_gguf_has(const an_gguf *g, const char *key);
/* The name of note i, counted from 0, in the file's order. Returns 0; -1 when
 * it was cut to fit; 1, and "", when the file has no more notes. */
int an_gguf_note_name(const an_gguf *g, uint64_t i, char *out, size_t max);

/* Numbers that a kind packs together: 1 for the plain ones, 32, or 256 for
 * those with K in their name; 0 for an unknown kind. A row is so many groups. */
int an_gguf_group(uint32_t type);
/* Bytes that a row of n numbers takes, 0 for an unknown kind or an n that
 * is not a whole number of groups. */
size_t an_gguf_row_bytes(uint32_t type, uint64_t n);

typedef struct {
    const char *name;
    uint64_t dim[2];
    const float *data; /* dim[0] * dim[1] numbers, a row of dim[0] after another */
} an_gguf_out;

/* A note at the start of a file: a text, or where text is NULL a number,
 * written as a float of four bytes or, with whole set, as a count. */
typedef struct {
    const char *key, *text;
    double number;
    int whole;
} an_gguf_note;

/* Writes a file with these notes and matrices, and hands it to the disk
 * before it returns. Returns 0, or -1 with a message in err. */
int an_gguf_write(const char *path, const an_gguf_note *notes, int n_notes, const an_gguf_out *t, int n, char *err, size_t errlen);

/* Writes an adapter that llama.cpp loads with --adapter: arch is the model's
 * general.architecture, alpha what the sizes of the changes are scaled by
 * (divided by the rank). Returns 0, or -1 with a message in err. */
int an_gguf_write_adapter(const char *path, const char *arch, float alpha, const an_gguf_out *t, int n, char *err, size_t errlen);

#endif
