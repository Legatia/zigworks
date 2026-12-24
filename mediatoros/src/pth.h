/* Internal: a weights file as PyTorch writes it (.pth), read without PyTorch.
 *
 * Such a file is a zip that holds nothing packed: one entry of numbers for
 * each tensor, and a pickle that says which entry is which tensor, of what
 * shape and under what name. A pickle is a small program, and the one Python
 * runs can do anything. Here it is read by a reader that knows the two dozen
 * instructions such a file needs and the names it may use: an ordered
 * dictionary, a tensor and its storage. Anything else, and the file is
 * refused. Nothing in it is ever run.
 *
 * Only tensors of 32-bit floating point are handed out; others are passed over. */
#ifndef MEDIATOROS_PTH_H
#define MEDIATOROS_PTH_H

#include <stddef.h>

#define AN_PTH_DIMS 4

typedef struct {
    const char *name;
    int dims;
    int shape[AN_PTH_DIMS];
    size_t count;      /* how many numbers: the shape multiplied out */
    const float *data; /* row after row */
} an_pth_tensor;

typedef struct an_pth an_pth;

/* NULL and a message if it is not such a file. The bytes have to stay until
 * an_pth_free: tensors point into them where they lie well. */
an_pth *an_pth_read(const unsigned char *bytes, size_t len, char *err, size_t errlen);
/* The same for a file, which is read whole and kept. */
an_pth *an_pth_open(const char *path, char *err, size_t errlen);
void an_pth_free(an_pth *p);

int an_pth_count(const an_pth *p);
const an_pth_tensor *an_pth_at(const an_pth *p, int i);
const an_pth_tensor *an_pth_find(const an_pth *p, const char *name);

/* Whole numbers that stand beside the tensors under a name, such as
 * "sample_rate" or "encoder_rates": one, or a list. Returns how many there
 * are, 0 if the name is not there, -1 if it is something else or more than max. */
int an_pth_numbers(const an_pth *p, const char *key, long *out, int max);

#endif
