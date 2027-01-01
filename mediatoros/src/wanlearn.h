/* Internal: training an adapter for a Wan model from clips and texts that
 * were made ready in files (wanlearn.c). */
#ifndef MEDIATOROS_WANLEARN_H
#define MEDIATOROS_WANLEARN_H

#include "wan.h"

#include <stddef.h>
#include <stdint.h>

enum { AN_WL_SIDES = 8, AN_WL_TEXT_ROWS = 512 /* as every Wan reads its text */ };

/* How a file NumPy wrote says its numbers are laid out: its sides, the
 * first as it writes them. A plain file says nothing, and has none. */
typedef struct {
    int n;
    size_t side[AN_WL_SIDES];
} an_wl_layout;

/* A file of plain numbers of 32 bits, as this computer keeps them, or one
 * NumPy wrote of the same, with how that one says they are laid out. NULL
 * for a file that cannot be read, a NumPy file of another kind of number or
 * written the other way round, and one that does not hold as many numbers
 * as its sides make. The caller frees it. */
float *an_wl_numbers(const char *path, size_t *count, an_wl_layout *as);
/* `as`, written as NumPy writes it; nothing for a file that says nothing. */
const char *an_wl_sides(const an_wl_layout *as, char *out, size_t cap);
/* Whether a file laid out as `as` ends in sides of `a` and `b` (any, for an
 * `a` of 0). A file that says nothing of its sides passes: a plain one, or
 * NumPy's with all its numbers in one row. */
int an_wl_ends_in(const an_wl_layout *as, size_t a, size_t b);

/* Chance from a bell curve: the same numbers for the same seed. */
void an_wl_bells(float *out, size_t n, uint64_t seed);
/* Wan's makers draw a time evenly and then move it towards more noise. */
double an_wl_shifted(double u, double shift);

typedef struct {
    const char *clips, *text; /* files of numbers */
    int steps, held, seed;
    int each; /* rows of text for every clip, in the clips' order; 0: one text for all; -1: as the texts' file says */
    double rate;
} an_wl_lesson;

/* Learns from the clips in a file, all but the last `held`, which are held
 * back to measure with: `before` and `after` take the loss on those, first
 * where they show through the noise, then from noise alone, at times and
 * noises that are the same both times. Each step takes a clip by chance, a
 * noise, and a time drawn evenly and shifted by three. The adapter named in
 * the options is written every 50 steps and at the end; with `from` set
 * there, the run goes on from that adapter, its chance included. What it
 * does is told on stdout. Returns 0, or 1 with the reason in why.
 *
 * With no frames named in the options, the clips' size is taken from what
 * their file says: (clips, numbers to a place, frames, rows, columns) as
 * NumPy writes it, or without the frames for single pictures. With `each`
 * of -1 the texts' file says in the same way whether there is one text for
 * all, (1, rows, numbers) or (rows, numbers), or one for each clip, (clips,
 * rows, numbers). */
int an_wl_learn(const an_wan_opts *o, const an_wl_lesson *l, double before[2], double after[2], char *why, size_t cap);

#endif
