/* Internal: the sound codec of a speech model (DAC, the Descript Audio Codec).
 *
 * A speech model such as OuteTTS 1.0 does not write sound. It writes codes,
 * a few for each 75th of a second, and a codec turns sound into those codes
 * and the codes back into sound. This is that codec, both ways, on the CPU:
 * rows of convolutions with an activation called snake between them, and a
 * set of code books in the middle. Its weights are read from the file their
 * makers publish (pth.h), so nothing else has to be installed.
 *
 * Written from the published source of the codec (descript-audio-codec,
 * MIT) and of the speech model's library (outetts, Apache-2.0), read in
 * December 2026: sound is cut into pieces and levelled as that library does
 * it, so that the codes are the ones the model was trained on. */
#ifndef MEDIATOROS_DAC_H
#define MEDIATOROS_DAC_H

#include "pth.h"

#include <stddef.h>

typedef struct an_dac an_dac;

/* threads: 0 for one for every two the system shows. What is needed of the
 * weights is copied: they may be freed afterwards. NULL and a message if
 * they are not a codec of this kind. */
an_dac *an_dac_new(const an_pth *weights, int threads, char *err, size_t errlen);
an_dac *an_dac_open(const char *path, int threads, char *err, size_t errlen);
void an_dac_free(an_dac *d);

int an_dac_hop(const an_dac *d);       /* samples for one step of codes */
int an_dac_books(const an_dac *d);     /* codes for one step */
int an_dac_book_size(const an_dac *d); /* a code is below this */
long an_dac_rate(const an_dac *d);     /* samples a second */

/* Codes to sound. codes[book * steps + step]. With level, the sound is
 * brought to the loudness the library brings it to. Returns the samples, to
 * be freed, and how many; NULL and a message on a code that is none, or
 * when out of memory. */
float *an_dac_decode(an_dac *d, const int *codes, int steps, int level, size_t *n, char *err, size_t errlen);

/* Sound to codes, laid out as above, to be freed. With level, the sound is
 * levelled first. */
int *an_dac_encode(an_dac *d, const float *sound, size_t n, int level, int *steps, char *err, size_t errlen);

#endif
