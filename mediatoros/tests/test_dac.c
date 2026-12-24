/* The sound codec (dac.c) on the tiny codec of tests/tiny_codec.pth: it has
 * to make of sound and of codes what the codec in NumPy makes of them
 * (tests/codec_expect.h). */
#include "../src/dac.h"
#include "../src/files.h"
#include "../src/sound.h"
#include "codec_expect.h"
#include "sound_for_tests.h"
#include "t.h"

#include <stdlib.h>

static unsigned char *whole(const char *path, size_t *len)
{
    FILE *f = an_fopen(path, "rb");
    unsigned char *b = (unsigned char *)malloc(1 << 20);
    *len = f && b ? fread(b, 1, 1 << 20, f) : 0;
    if (f) fclose(f);
    return b;
}

/* Steps at which the codes differ from the expected ones, not counting those
 * where two entries were all but equally near. */
static int differ(const int *codes, const unsigned char *expected, int steps, const int *near, int n_near)
{
    int bad = 0;
    for (int t = 0; t < steps; t++) {
        int skip = 0, off = 0;
        for (int i = 0; i < n_near; i++) skip |= near[i] == t;
        for (int b = 0; b < TINY_BOOKS; b++) off |= codes[b * steps + t] != expected[b * steps + t];
        bad += off && !skip;
    }
    return bad;
}

static void sound_to_codes(an_dac *d)
{
    float *sound = (float *)malloc(ENC_SAMPLES * sizeof(float));
    char err[300] = "";
    int steps = 0, *codes;
    if (!sound) return;
    tests_sound(sound, ENC_SAMPLES, 37, 11, 7);
    codes = an_dac_encode(d, sound, ENC_SAMPLES, 1, &steps, err, sizeof(err));
    CHECK(codes && steps == ENC_STEPS);
    if (codes && steps == ENC_STEPS) CHECK(differ(codes, ENC_CODES, steps, ENC_NEAR, ENC_NEAR_N) == 0);
    free(codes);
    /* as it comes, and a last step that is only half sound */
    codes = an_dac_encode(d, sound, PLAIN_SAMPLES, 0, &steps, err, sizeof(err));
    CHECK(codes && steps == PLAIN_STEPS);
    if (codes && steps == PLAIN_STEPS) CHECK(differ(codes, PLAIN_CODES, steps, PLAIN_NEAR, PLAIN_NEAR_N) == 0);
    free(codes);
    steps = 7;
    codes = an_dac_encode(d, sound, 0, 1, &steps, err, sizeof(err));
    CHECK(codes && steps == 0);
    free(codes);
    free(sound);
}

static float *made_sound(an_dac *d, int steps, int level, size_t *n)
{
    int *codes = (int *)malloc((size_t)DEC_STEPS * TINY_BOOKS * sizeof(int));
    unsigned long seed = 99;
    char err[300] = "";
    float *y;
    if (!codes) return NULL;
    for (int i = 0; i < DEC_STEPS * TINY_BOOKS; i++) codes[i] = (int)(tests_number(&seed) % TINY_BOOK_SIZE);
    if (steps != DEC_STEPS) /* the first steps of each book */
        for (int b = 1; b < TINY_BOOKS; b++)
            for (int t = 0; t < steps; t++) codes[b * steps + t] = codes[b * DEC_STEPS + t];
    y = an_dac_decode(d, codes, steps, level, n, err, sizeof(err));
    if (!y) fprintf(stderr, "%s\n", err);
    free(codes);
    return y;
}

static void codes_to_sound(an_dac *d, an_dac *one_thread)
{
    size_t n = 0, n1 = 0;
    float *y = made_sound(d, DEC_STEPS, 0, &n), *y1;
    char err[300] = "";
    int bad[TINY_BOOKS * 2] = {0, 1, 2, TINY_BOOK_SIZE};
    CHECK(y && n == DEC_SAMPLES);
    if (y && n == DEC_SAMPLES) {
        double worst = 0;
        int n_blocks = (int)(sizeof(DEC_SUMS) / sizeof(DEC_SUMS[0]));
        for (int i = 0; i < DEC_SPOTS; i++) {
            double miss = fabs(y[DEC_AT[i]] - DEC_VALUE[i]);
            worst = miss > worst ? miss : worst;
        }
        CHECK(worst < 2e-5);
        if (!(worst < 2e-5)) fprintf(stderr, "  furthest from the expected sample: %g\n", worst);
        CHECK(n_blocks == (DEC_SAMPLES + DEC_BLOCK - 1) / DEC_BLOCK);
        for (int b = 0; b < n_blocks; b++) {
            double sum = 0;
            for (int i = b * DEC_BLOCK; i < (b + 1) * DEC_BLOCK && i < DEC_SAMPLES; i++) sum += fabs(y[i]);
            CHECK_NEAR(sum, DEC_SUMS[b], 1e-5);
        }
    }
    /* the number of threads changes who does the work, not what comes out */
    y1 = made_sound(one_thread, DEC_STEPS, 0, &n1);
    CHECK(y && y1 && n1 == n && memcmp(y, y1, n * sizeof(float)) == 0);
    free(y1);
    free(y);

    y = made_sound(d, DEC_STEPS, 1, &n);
    CHECK(y && n == DEC_SAMPLES);
    for (int i = 0; y && n == DEC_SAMPLES && i < 5; i++) CHECK(fabs(y[DEC_LEVELLED_AT[i]] - DEC_LEVELLED[i]) < 1e-4 * (fabs(DEC_LEVELLED[i]) + 0.01));
    if (y) CHECK(fabs(an_loud_measure(y, n, TINY_RATE) - DEC_LEVELLED_LUFS) < 1e-3);
    free(y);

    y = made_sound(d, 3, 0, &n);
    CHECK(y && n == DEC_SHORT_SAMPLES);
    for (size_t i = 0; y && n == DEC_SHORT_SAMPLES && i < n; i++) CHECK(fabs(y[i] - DEC_SHORT[i]) < 2e-5);
    free(y);

    n = 7;
    y = an_dac_decode(d, bad, 0, 1, &n, err, sizeof(err));
    CHECK(y && n == 0);
    free(y);
    /* a code that is none */
    CHECK(an_dac_decode(d, bad, 2, 0, &n, err, sizeof(err)) == NULL && strstr(err, "8 is no code"));
    bad[3] = -1;
    CHECK(an_dac_decode(d, bad, 2, 0, &n, err, sizeof(err)) == NULL && strstr(err, "-1 is no code"));
    bad[3] = 7;
    y = an_dac_decode(d, bad, 2, 0, &n, err, sizeof(err));
    CHECK(y && n == 2 * TINY_HOP - 2);
    free(y);
}

/* The file with one name in it changed: not a codec any more, and it says what is missing. */
static void not_a_codec(const unsigned char *b, size_t len, const char *name, const char *becomes, const char *says)
{
    unsigned char *c = (unsigned char *)malloc(len);
    size_t n = strlen(name);
    char err[300] = "";
    an_pth *w;
    int changed = 0;
    if (!c) return;
    memcpy(c, b, len);
    for (size_t i = 0; i + n <= len; i++)
        if (memcmp(c + i, name, n) == 0) {
            memcpy(c + i, becomes, n);
            changed++;
        }
    CHECK(changed == 1);
    w = an_pth_read(c, len, err, sizeof(err));
    CHECK(w != NULL);
    if (w) {
        an_dac *d = an_dac_new(w, 1, err, sizeof(err));
        CHECK(d == NULL && strstr(err, says));
        if (d || !strstr(err, says)) fprintf(stderr, "  %s -> %s: %s\n", name, becomes, d ? "taken" : err);
        an_dac_free(d);
        an_pth_free(w);
    }
    free(c);
}

/* The same codec with its first book alone (tests/tiny_codec1.pth): nothing
 * here counts on two. */
static void one_book(const char *path)
{
    char err[300] = "";
    an_dac *d = an_dac_open(path, 2, err, sizeof(err));
    float *sound = (float *)malloc(ENC_SAMPLES * sizeof(float)), *y;
    int steps = 0, *codes, made[DEC1_STEPS];
    unsigned long seed = 99;
    size_t n = 0;
    CHECK(d != NULL);
    if (!d || !sound) {
        fprintf(stderr, "%s\n", err);
        an_dac_free(d);
        free(sound);
        return;
    }
    CHECK(an_dac_books(d) == 1 && an_dac_hop(d) == TINY_HOP && an_dac_book_size(d) == TINY_BOOK_SIZE && an_dac_rate(d) == TINY_RATE);
    /* the first book does not go by what comes after it */
    tests_sound(sound, ENC_SAMPLES, 37, 11, 7);
    codes = an_dac_encode(d, sound, ENC_SAMPLES, 1, &steps, err, sizeof(err));
    CHECK(codes && steps == ENC_STEPS);
    if (codes && steps == ENC_STEPS) {
        int bad = 0;
        for (int t = 0; t < steps; t++) {
            int skip = 0;
            for (int i = 0; i < ENC_NEAR_N; i++) skip |= ENC_NEAR[i] == t;
            bad += !skip && codes[t] != ENC_CODES[t];
        }
        CHECK(bad == 0);
    }
    free(codes);
    free(sound);
    for (int t = 0; t < DEC1_STEPS; t++) made[t] = (int)(tests_number(&seed) % TINY_BOOK_SIZE);
    y = an_dac_decode(d, made, DEC1_STEPS, 0, &n, err, sizeof(err));
    CHECK(y && n == DEC1_SAMPLES);
    if (y && n == DEC1_SAMPLES)
        for (int i = 0; i < 5; i++) CHECK(fabs(y[DEC1_AT[i]] - DEC1_VALUE[i]) < 2e-5);
    free(y);
    an_dac_free(d);
}

int main(int argc, char **argv)
{
    char err[300] = "";
    an_dac *d, *one;
    unsigned char *b;
    size_t len = 0;
    if (argc < 5) {
        fprintf(stderr, "usage: test_dac tests/tiny_codec.pth tests/tiny_codec1.pth tests/far_codec.pth tests/wide_codec.pth\n");
        return 2;
    }
    one_book(argv[2]);
    /* tests/far_codec.pth is of a codec with 128 * 129 samples to a step of
     * codes: more than this one takes, and it says so before any sound is
     * asked of it. What a file says of its layers is multiplied into the
     * lengths of everything the codec makes. */
    CHECK(an_dac_open(argv[3], 1, err, sizeof(err)) == NULL && strstr(err, "far_codec.pth") && strstr(err, "more samples to a step"));
    if (!strstr(err, "more samples to a step")) fprintf(stderr, "  far_codec.pth: %s\n", err);
    err[0] = '\0';
    /* and tests/wide_codec.pth of one whose sound depends on 257 steps of
     * codes to either side: sound is made a stretch at a time with that much
     * around it, so this has a limit too */
    CHECK(an_dac_open(argv[4], 1, err, sizeof(err)) == NULL && strstr(err, "wide_codec.pth") && strstr(err, "reach further"));
    if (!strstr(err, "reach further")) fprintf(stderr, "  wide_codec.pth: %s\n", err);
    err[0] = '\0';
    d = an_dac_open(argv[1], 3, err, sizeof(err));
    one = an_dac_open(argv[1], 1, err, sizeof(err));
    CHECK(d && one);
    if (d && one) {
        CHECK(an_dac_hop(d) == TINY_HOP && an_dac_books(d) == TINY_BOOKS && an_dac_book_size(d) == TINY_BOOK_SIZE && an_dac_rate(d) == TINY_RATE);
        sound_to_codes(d);
        sound_to_codes(one);
        codes_to_sound(d, one);
    } else fprintf(stderr, "%s\n", err);
    an_dac_free(d);
    an_dac_free(one);
    an_dac_free(NULL);

    CHECK(an_dac_open("no-such.pth", 1, err, sizeof(err)) == NULL && strstr(err, "no-such.pth"));
    b = whole(argv[1], &len);
    if (b && len == TINY_BYTES) {
        not_a_codec(b, len, "decoder.model.0.bias", "decoder.model.0.bia_", "decoder.model.0");
        not_a_codec(b, len, "encoder.block.2.block.3.alpha", "encoder.block.2.block.3.alph_", "encoder.block.2.block.3.alpha");
        not_a_codec(b, len, "quantizer.quantizers.0.codebook.weight", "quantizer.quantizers.0.codebook.weigh_", "no code books");
        not_a_codec(b, len, "quantizer.quantizers.1.out_proj.weight_v", "quantizer.quantizers.1.out_proj.weight_x", "quantizer.quantizers.1.out_proj");
        not_a_codec(b, len, "sample_rate", "sample_rat_", "samples a second");
        not_a_codec(b, len, "decoder.model.2.block.1.weight_g", "decoder.model.2.block.1.weight_x", "decoder.model.2.block.1");
    } else FAIL("the tiny codec is not the one the expected numbers are of");
    free(b);
    return t_report("dac");
}
