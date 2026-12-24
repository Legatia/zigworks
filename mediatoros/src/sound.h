/* Internal: sound as samples. Files of it, how loud it is, and the three
 * things a speech model is told about a stretch of it.
 *
 * The loudness is measured as the model's library does it (pyloudnorm, after
 * ITU-R BS.1770-4), and the three measurements as that library's
 * audio_processor does (outetts, version/v3, read in December 2026), so that
 * what is made here is what the model was trained on. */
#ifndef MEDIATOROS_SOUND_H
#define MEDIATOROS_SOUND_H

#include <stddef.h>

/* The samples of a WAV file, each -1 to 1, and how many a second. Whole
 * numbers of 8, 16, 24 or 32 bits or 32-bit floating point; several channels
 * become one, their mean. NULL and a message for anything else. */
float *an_wav_read(const char *path, size_t *n, long *rate, char *err, size_t errlen);
/* The same at `rate` samples a second, whatever the file has. */
float *an_wav_read_at(const char *path, long rate, size_t *n, char *err, size_t errlen);
/* The same out of bytes that are a WAV file. */
float *an_wav_parse(const unsigned char *b, size_t len, size_t *n, long *rate, char *err, size_t errlen);

/* Writes one channel of 16 bits, whole or not at all. Returns 0 or -1. */
int an_wav_write(const char *path, const float *x, size_t n, long rate);

/* The same sound at another number of samples a second. NULL when out of memory. */
float *an_resample(const float *x, size_t n, long from, long to, size_t *out_n);

/* How loud, in LUFS. -HUGE_VAL for silence and for less than the 0.4 s the
 * measure works in; NaN when out of memory. */
double an_loud_measure(const float *x, size_t n, long rate);
/* Brings x to -18 LUFS, and below a peak of -1 dB if it then goes above
 * that. Silence stays as it is. Returns 0, or -1 when out of memory. */
int an_loud_level(float *x, size_t n, long rate);

/* How loud, how bright and how high a stretch is, each 0 to 100. Returns 0,
 * or -1 when out of memory. Nothing, or something that is no number: all 0. */
int an_sound_features(const float *x, size_t n, long rate, int *energy, int *centroid, int *pitch);

#endif
