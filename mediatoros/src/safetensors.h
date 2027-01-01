/* Internal: a weights file in the safetensors format, read without copying
 * it, and written. Models that make pictures and video come in it, and so do
 * the adapters trained for them.
 *
 * The format (github.com/huggingface/safetensors, "Format"): eight bytes that
 * say how long the list of contents is; that list, as JSON, with a name, a
 * kind of number, a shape and a place for each tensor, and under
 * "__metadata__" texts by name; then the numbers themselves, one tensor after
 * another. Nothing in a file can be run. It may still come from anywhere, so
 * nothing in it is believed before it is checked, and what the format's own
 * library refuses is refused here: a tensor that is not the size its shape
 * says, tensors that overlap or leave room between them or after them, a
 * name used twice (read in its source, safetensors/src/tensor.rs, on
 * 2026-12-25). Stricter than that library in three things: the list has to
 * start with its brace, as the format's description demands; it may be 4 MB
 * long, not 100; and a count has to be one that JSON holds exactly. */
#ifndef MEDIATOROS_SAFETENSORS_H
#define MEDIATOROS_SAFETENSORS_H

#include <stddef.h>
#include <stdint.h>

#define AN_ST_DIMS 8

/* How the numbers of a tensor are stored. OTHER is a kind this program does
 * not know, such as the 8-bit floating point some files are packed into. */
enum {
    AN_ST_F32, AN_ST_F16, AN_ST_BF16, AN_ST_F64,
    AN_ST_I64, AN_ST_I32, AN_ST_I16, AN_ST_I8,
    AN_ST_U64, AN_ST_U32, AN_ST_U16, AN_ST_U8,
    AN_ST_BOOL, AN_ST_OTHER
};

typedef struct {
    const char *name;
    int dims; /* 0 for a single number */
    uint64_t shape[AN_ST_DIMS];
    int type;
    uint64_t count;            /* how many numbers: the shape multiplied out */
    const unsigned char *data; /* in the file, the last dimension running fastest; it may lie at
                                * any address, also an odd one. NULL for OTHER */
    uint64_t bytes;
} an_st_tensor;

typedef struct an_st an_st;

/* Returns NULL with a message in err. The file stays mapped until the close. */
an_st *an_st_open(const char *path, char *err, size_t errlen);
/* The same for a file already in memory, which has to stay until the close. */
an_st *an_st_read(const unsigned char *bytes, size_t len, char *err, size_t errlen);
void an_st_close(an_st *s);

int an_st_count(const an_st *s);
/* In the order of the list. They lie one after another in memory, so one
 * found by its name is number `found - an_st_at(s, 0)`. */
const an_st_tensor *an_st_at(const an_st *s, int i);
const an_st_tensor *an_st_find(const an_st *s, const char *name);
/* A text from the file's notes. Returns 0, or -1 when it is not there or
 * does not fit. */
int an_st_note(const an_st *s, const char *key, char *out, size_t max);

/* n numbers of a tensor, from number `from` on, as floats. Returns 0, or -1
 * for a kind that is no floating point, or for numbers it does not have. */
int an_st_floats(const an_st_tensor *t, uint64_t from, uint64_t n, float *out);

typedef struct {
    const char *name;
    int dims;
    uint64_t shape[AN_ST_DIMS];
    const float *data;
} an_st_out;

typedef struct {
    const char *key, *text;
} an_st_text;

/* Writes a file with these notes and tensors, as 32-bit floating point, and
 * hands it to the disk before it returns. Returns 0, or -1 with a message in
 * err: a name used twice or not in UTF-8, or the disk. */
int an_st_write(const char *path, const an_st_text *notes, int n_notes, const an_st_out *t, int n, char *err, size_t errlen);

#endif
