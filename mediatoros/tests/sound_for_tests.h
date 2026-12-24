/* The sound and the codes that the tests of the sound codec make for
 * themselves, the same way scripts/voice/make-test-codec.py makes them. */
#ifndef MEDIATOROS_SOUND_FOR_TESTS_H
#define MEDIATOROS_SOUND_FOR_TESTS_H

#include <stddef.h>

static unsigned long tests_number(unsigned long *s)
{
    *s = (*s * 1103515245ul + 12345ul) & 0x7FFFFFFFul;
    return (*s >> 16) & 0x7FFFul;
}

/* Two triangles and noise, louder and quieter by turns. */
static void tests_sound(float *out, size_t n, int p1, int p2, unsigned long seed)
{
    for (size_t i = 0; i < n; i++) {
        long a = (long)(i % (size_t)p1) * 2 - p1, b = (long)(i % (size_t)p2) * 2 - p2;
        double t1 = (double)(a < 0 ? -a : a) / p1 - 0.5, t2 = (double)(b < 0 ? -b : b) / p2 - 0.5;
        double loud = 0.25 + 0.75 * ((double)((i / 1500) % 4) / 4.0);
        double noise = (double)tests_number(&seed) / 32768.0 - 0.5;
        out[i] = (float)(loud * (0.5 * t1 + 0.25 * t2 + 0.125 * noise));
    }
}

#endif
