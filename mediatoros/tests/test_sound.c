/* Sound as samples (sound.c): files of it, another rate, how loud it is and
 * the three measurements a speech model is told. The numbers to meet are
 * those of the codec in NumPy (tests/codec_expect.h). */
#include "../src/sound.h"

#include "codec_expect.h"
#include "sound_for_tests.h"
#include "t.h"

#include <stdint.h>
#include <stdlib.h>

#define PI 3.14159265358979323846

static void loud(const float *voice)
{
    float *x = (float *)malloc(LOUD_SAMPLES * sizeof(float));
    double top = 0;
    if (!x) return;
    CHECK(fabs(an_loud_measure(voice, LOUD_SAMPLES, 24000) - LOUD_LUFS) < 1e-6);
    CHECK(fabs(an_loud_measure(voice, LOUD_SAMPLES / 2, 24000) - LOUD_FIRST_HALF_LUFS) < 1e-6);
    CHECK(an_loud_measure(voice, 9000, 24000) == -HUGE_VAL); /* less than the 0.4 s the measure needs */
    {   /* a loud quarter and the rest quiet: what is far quieter than the whole comes to is left out */
        float *two = (float *)malloc(LOUD_SAMPLES * sizeof(float));
        for (int i = 0; two && i < LOUD_SAMPLES; i++) two[i] = i < LOUD_SAMPLES / 4 ? voice[i] : voice[i] * 0.02f;
        CHECK(two && fabs(an_loud_measure(two, LOUD_SAMPLES, 24000) - LOUD_TWO_LUFS) < 1e-6);
        free(two);
    }
    CHECK(an_loud_measure(voice, 0, 24000) == -HUGE_VAL);

    memcpy(x, voice, LOUD_SAMPLES * sizeof(float));
    CHECK(an_loud_level(x, LOUD_SAMPLES, 24000) == 0);
    for (int i = 0; i < 5; i++) CHECK_NEAR(x[LEVELLED_AT[i]], LEVELLED[i], 1e-5);
    CHECK(fabs(an_loud_measure(x, LOUD_SAMPLES, 24000) - LEVELLED_LUFS) < 1e-4);
    CHECK(fabs(LEVELLED_LUFS - -18.0) < 1e-3);

    /* too short to be measured as it is: measured with silence after it */
    memcpy(x, voice + 2000, 3000 * sizeof(float));
    CHECK(an_loud_level(x, 3000, 24000) == 0);
    CHECK_NEAR(x[0], BRIEF[0], 1e-5);
    CHECK_NEAR(x[1500], BRIEF[1], 1e-5);
    CHECK_NEAR(x[2999], BRIEF[2], 1e-5);

    /* one sample far above the rest: no louder than that it stays below the limit */
    memcpy(x, voice, 12000 * sizeof(float));
    x[5000] = 0.9f;
    CHECK(an_loud_level(x, 12000, 24000) == 0);
    for (int i = 0; i < 12000; i++) top = fabs(x[i]) > top ? fabs(x[i]) : top;
    CHECK_NEAR(top, PEAK_TOP, 1e-6);
    CHECK_NEAR(x[0], PEAKY[0], 1e-5);
    CHECK_NEAR(x[4000], PEAKY[1], 1e-5);
    CHECK_NEAR(x[5000], PEAKY[2], 1e-5);
    CHECK_NEAR(x[11999], PEAKY[3], 1e-5);

    /* silence stays silence, and nothing is nothing */
    memset(x, 0, 9000 * sizeof(float));
    CHECK(an_loud_level(x, 9000, 24000) == 0 && x[0] == 0 && x[8999] == 0);
    CHECK(an_loud_level(x, 0, 24000) == 0);
    free(x);
}

static void features(const float *voice)
{
    int e, c, p;
    float odd[4] = {0.1f, 0.2f, 0.3f, 0.4f};
    float *zero = (float *)calloc(1000, sizeof(float));
    for (int i = 0; i < FEATURES_N; i++) {
        const int *f = FEATURES[i];
        CHECK(an_sound_features(voice + f[0], (size_t)f[1], 24000, &e, &c, &p) == 0);
        CHECK(e == f[2]);
        CHECK(c == f[3]);
        CHECK(p == f[4]);
        if (e != f[2] || c != f[3] || p != f[4]) fprintf(stderr, "  from %d, %d samples: %d %d %d, expected %d %d %d\n", f[0], f[1], e, c, p, f[2], f[3], f[4]);
    }
    for (int i = 0; i < TONES_N; i++) { /* tones, up to both ends of where a pitch is looked for */
        float tone[6000];
        for (int k = 0; k < 6000; k++) tone[k] = (float)(0.3 * sin(2 * 3.141592653589793 * TONES[i][0] * k / 24000.0));
        CHECK(an_sound_features(tone, 6000, 24000, &e, &c, &p) == 0 && p == TONES[i][1]);
        if (p != TONES[i][1]) fprintf(stderr, "  a tone of %d Hz: pitch %d, expected %d\n", TONES[i][0], p, TONES[i][1]);
    }
    CHECK(zero && an_sound_features(zero, 1000, 24000, &e, &c, &p) == 0);
    CHECK(e == FEATURES_SILENCE[0] && c == FEATURES_SILENCE[1] && p == FEATURES_SILENCE[2]);
    e = c = p = 7;
    CHECK(an_sound_features(voice, 0, 24000, &e, &c, &p) == 0 && e == 0 && c == 0 && p == 0);
    odd[2] = (float)NAN;
    e = c = p = 7;
    CHECK(an_sound_features(odd, 4, 24000, &e, &c, &p) == 0 && e == 0 && c == 0 && p == 0);
    /* a sound above full scale, as a floating-point file can hold: each is still from 0 to 100,
     * which is all the marks a profile has */
    if (zero) {
        for (int k = 0; k < 1000; k++) zero[k] = (float)(900.0 * sin(2 * 3.141592653589793 * 200 * k / 24000.0));
        CHECK(an_sound_features(zero, 1000, 24000, &e, &c, &p) == 0 && e == 100 && c >= 0 && c <= 100 && p >= 0 && p <= 100);
    }
    free(zero);
}

/* ---------- files -------------------------------------------------------- */

static size_t put(unsigned char *b, size_t at, const char *tag, unsigned long size)
{
    memcpy(b + at, tag, 4);
    b[at + 4] = (unsigned char)(size & 255), b[at + 5] = (unsigned char)(size >> 8 & 255), b[at + 6] = (unsigned char)(size >> 16 & 255), b[at + 7] = (unsigned char)(size >> 24);
    return at + 8;
}

/* A WAV file in memory: `frames` of `channels`, each sample `bits` wide. Returns its length. */
static size_t make_wav(unsigned char *b, unsigned kind, unsigned channels, unsigned long rate, unsigned bits, const unsigned char *data, size_t bytes,
                       int with_note)
{
    size_t at = 12;
    memcpy(b, "RIFF\0\0\0\0WAVE", 12);
    if (with_note) { /* something else first, of an odd length: a byte of filling follows it */
        at = put(b, at, "LIST", 5);
        memcpy(b + at, "notes\0", 6);
        at += 6;
    }
    at = put(b, at, "fmt ", kind == 0xFFFE ? 40 : 16);
    memset(b + at, 0, 40);
    b[at] = (unsigned char)(kind & 255), b[at + 1] = (unsigned char)(kind >> 8);
    b[at + 2] = (unsigned char)channels;
    b[at + 4] = (unsigned char)(rate & 255), b[at + 5] = (unsigned char)(rate >> 8 & 255), b[at + 6] = (unsigned char)(rate >> 16 & 255);
    b[at + 12] = (unsigned char)(channels * bits / 8);
    b[at + 14] = (unsigned char)bits;
    if (kind == 0xFFFE) b[at + 16] = 22, b[at + 24] = 1; /* the long form: whole numbers, said further on */
    at += kind == 0xFFFE ? 40 : 16;
    at = put(b, at, "data", (unsigned long)bytes);
    memcpy(b + at, data, bytes);
    return at + bytes;
}

static void files(void)
{
    unsigned char b[600], d[64];
    char err[300] = "";
    size_t n = 0, len;
    long rate = 0;
    float *x, out[5] = {0.0f, 0.5f, -0.5f, 1.5f, -1.0f};

    /* written and read again */
    CHECK(an_wav_write("t.wav", out, 5, 24000) == 0);
    x = an_wav_read("t.wav", &n, &rate, err, sizeof(err));
    CHECK(x && n == 5 && rate == 24000);
    if (x) {
        CHECK(x[0] == 0.0f);
        CHECK(fabs(x[1] - 0.5) < 1.0 / 32000 && fabs(x[2] + 0.5) < 1.0 / 32000);
        CHECK(fabs(x[3] - 1.0) < 1.0 / 32000 && fabs(x[4] + 1.0) < 1.0 / 32000); /* what is too loud is held at the limit */
    }
    free(x);
    CHECK(an_wav_read("no-such.wav", &n, &rate, err, sizeof(err)) == NULL && strstr(err, "no-such.wav"));
    CHECK(an_wav_write("no-such-folder/t.wav", out, 5, 24000) != 0);
    { /* a file read at another rate than it has: the same tone, with as many samples as that takes */
        enum { N = 8000 };
        float *tone = (float *)malloc(N * sizeof(float)), *half, *same;
        size_t n_half = 0, n_same = 0;
        double worst = 0;
        long has = 0;
        char why[400] = "";
        for (int i = 0; tone && i < N; i++) tone[i] = (float)(0.5 * sin(6.283185307179586 * 440.0 * i / 8000.0));
        CHECK(tone && an_wav_write("tone.wav", tone, N, 8000) == 0);
        half = an_wav_read_at("tone.wav", 4000, &n_half, why, sizeof(why));
        same = an_wav_read_at("tone.wav", 8000, &n_same, why, sizeof(why));
        free(tone);
        tone = an_wav_read("tone.wav", &n_same, &has, why, sizeof(why));
        CHECK(half && n_half == N / 2 && same && tone && has == 8000 && n_same == N);
        for (size_t i = 200; half && i + 200 < n_half; i++) {
            double miss = fabs(half[i] - 0.5 * sin(6.283185307179586 * 440.0 * (double)i / 4000.0));
            worst = miss > worst ? miss : worst;
        }
        CHECK(worst < 1e-3);
        if (same && tone) CHECK(memcmp(same, tone, N * sizeof(float)) == 0);
        why[0] = '\0';
        CHECK(an_wav_read_at("no-such.wav", 4000, &n_half, why, sizeof(why)) == NULL && strstr(why, "no-such.wav"));
        free(half), free(same), free(tone);
        remove("tone.wav");
    }

    /* 16 bits, two channels: the mean of the two */
    memcpy(d, "\x00\x40\x00\x20\x00\xC0\x00\xC0", 8); /* (0.5, 0.25), (-0.5, -0.5) */
    len = make_wav(b, 1, 2, 16000, 16, d, 8, 0);
    x = an_wav_parse(b, len, &n, &rate, err, sizeof(err));
    CHECK(x && n == 2 && rate == 16000 && x[0] == 0.375f && x[1] == -0.5f);
    free(x);
    /* with something else before the sound, and in the long form */
    len = make_wav(b, 0xFFFE, 2, 16000, 16, d, 8, 1);
    x = an_wav_parse(b, len, &n, &rate, err, sizeof(err));
    CHECK(x && n == 2 && rate == 16000 && x[0] == 0.375f && x[1] == -0.5f);
    free(x);
    /* 8 bits (0 to 255), 24 bits, 32 bits, and 32-bit floating point */
    memcpy(d, "\x80\xC0\x00", 3);
    len = make_wav(b, 1, 1, 8000, 8, d, 3, 0);
    x = an_wav_parse(b, len, &n, &rate, err, sizeof(err));
    CHECK(x && n == 3 && rate == 8000 && x[0] == 0.0f && x[1] == 0.5f && x[2] == -1.0f);
    free(x);
    memcpy(d, "\x00\x00\x40\x00\x00\xC0", 6);
    len = make_wav(b, 1, 1, 48000, 24, d, 6, 0);
    x = an_wav_parse(b, len, &n, &rate, err, sizeof(err));
    CHECK(x && n == 2 && rate == 48000 && x[0] == 0.5f && x[1] == -0.5f);
    free(x);
    memcpy(d, "\x00\x00\x00\x40\x00\x00\x00\xC0", 8);
    len = make_wav(b, 1, 1, 44100, 32, d, 8, 0);
    x = an_wav_parse(b, len, &n, &rate, err, sizeof(err));
    CHECK(x && n == 2 && rate == 44100 && x[0] == 0.5f && x[1] == -0.5f);
    free(x);
    {
        float two[2] = {0.25f, -0.75f};
        memcpy(d, two, 8);
        len = make_wav(b, 3, 1, 24000, 32, d, 8, 0);
        x = an_wav_parse(b, len, &n, &rate, err, sizeof(err));
        CHECK(x && n == 2 && x[0] == 0.25f && x[1] == -0.75f);
        free(x);
        /* what is no number is silence; above full scale it is still sound, up to a point */
        two[0] = (float)NAN, two[1] = 999.0f;
        memcpy(d, two, 8);
        len = make_wav(b, 3, 1, 24000, 32, d, 8, 0);
        x = an_wav_parse(b, len, &n, &rate, err, sizeof(err));
        CHECK(x && n == 2 && x[0] == 0.0f && x[1] == 999.0f);
        free(x);
        /* and beyond that point, or without end, it is no sound: nothing is worked out of it */
        for (int i = 0; i < 4; i++) {
            static const unsigned long no_sound[4] = {0x447A4000ul /* 1001 */, 0xF149F2CAul /* -1e30 */, 0x7F800000ul /* without end */, 0xFF800000ul};
            two[0] = 0.5f;
            memcpy(d, two, 4);
            for (int k = 0; k < 4; k++) d[4 + k] = (unsigned char)(no_sound[i] >> (8 * k) & 255);
            len = make_wav(b, 3, 1, 24000, 32, d, 8, 0);
            err[0] = '\0';
            x = an_wav_parse(b, len, &n, &rate, err, sizeof(err));
            CHECK(x == NULL && strstr(err, "beyond 1000"));
            free(x);
        }
    }
    /* a file that says it has more sound than it has: what is there */
    memset(d, 0, sizeof(d));
    d[1] = 0x40;
    len = make_wav(b, 1, 1, 24000, 16, d, 40, 0);
    x = an_wav_parse(b, len - 30, &n, &rate, err, sizeof(err));
    CHECK(x && n == 5 && x[0] == 0.5f);
    free(x);

    /* not for this reader, each with its reason */
    len = make_wav(b, 2, 1, 24000, 16, d, 8, 0); /* packed in a way it does not unpack */
    CHECK(an_wav_parse(b, len, &n, &rate, err, sizeof(err)) == NULL && strstr(err, "kind"));
    len = make_wav(b, 1, 1, 24000, 12, d, 8, 0);
    CHECK(an_wav_parse(b, len, &n, &rate, err, sizeof(err)) == NULL && strstr(err, "kind"));
    len = make_wav(b, 1, 0, 24000, 16, d, 8, 0);
    CHECK(an_wav_parse(b, len, &n, &rate, err, sizeof(err)) == NULL);
    len = make_wav(b, 1, 1, 24000, 16, d, 1, 0);
    CHECK(an_wav_parse(b, len, &n, &rate, err, sizeof(err)) == NULL && strstr(err, "no sound"));
    len = make_wav(b, 1, 1, 24000, 16, d, 8, 0);
    b[0] = 'X';
    CHECK(an_wav_parse(b, len, &n, &rate, err, sizeof(err)) == NULL && strstr(err, "not a WAV"));
    b[0] = 'R';
    memcpy(b + 36, "dat_", 4);
    CHECK(an_wav_parse(b, len, &n, &rate, err, sizeof(err)) == NULL && strstr(err, "not a WAV"));
    /* cut short anywhere: read or refused, nothing read past the end */
    len = make_wav(b, 0xFFFE, 2, 16000, 16, d, 8, 1);
    for (size_t cut = 0; cut <= len; cut++) {
        unsigned char *exact = (unsigned char *)malloc(cut ? cut : 1);
        memcpy(exact, b, cut);
        x = an_wav_parse(exact, cut, &n, &rate, err, sizeof(err));
        CHECK((x != NULL) == (cut + 4 >= len)); /* from the first whole pair of samples on */
        free(x);
        free(exact);
    }
}

/* ---------- another rate -------------------------------------------------- */

static void rates(void)
{
    enum { N = 4000 };
    float *x = (float *)malloc(2 * N * sizeof(float)), *y;
    size_t m = 0;
    double worst = 0;
    if (!x) return;

    /* a tone of 440 Hz at 16000 samples a second is the same tone at 24000 */
    for (int i = 0; i < N; i++) x[i] = (float)(0.5 * sin(2 * PI * 440.0 * i / 16000.0));
    y = an_resample(x, N, 16000, 24000, &m);
    CHECK(y && m == 6000);
    for (size_t j = 200; y && j + 200 < m; j++) {
        double miss = fabs(y[j] - 0.5 * sin(2 * PI * 440.0 * (double)j / 24000.0));
        worst = miss > worst ? miss : worst;
    }
    CHECK(worst < 1e-4);
    free(y);

    /* a high tone comes through too: at three quarters of what the lower of the two rates can
     * hold, going up and going down (at nine tenths it is 3 % weaker: there the filter begins) */
    for (int i = 0; i < N; i++) x[i] = (float)(0.5 * sin(2 * PI * 6000.0 * i / 16000.0));
    y = an_resample(x, N, 16000, 24000, &m);
    worst = 0;
    for (size_t j = 200; y && j + 200 < m; j++) {
        double miss = fabs(y[j] - 0.5 * sin(2 * PI * 6000.0 * (double)j / 24000.0));
        worst = miss > worst ? miss : worst;
    }
    CHECK(y && worst < 1e-3);
    if (!(worst < 1e-3)) fprintf(stderr, "  a tone of 6000 Hz from 16000 to 24000 samples a second is off by %g\n", worst);
    free(y);
    for (int i = 0; i < 2 * N; i++) x[i] = (float)(0.5 * sin(2 * PI * 9000.0 * i / 48000.0));
    y = an_resample(x, 2 * N, 48000, 24000, &m);
    worst = 0;
    for (size_t j = 200; y && j + 200 < m; j++) {
        double miss = fabs(y[j] - 0.5 * sin(2 * PI * 9000.0 * (double)j / 24000.0));
        worst = miss > worst ? miss : worst;
    }
    CHECK(y && worst < 1e-3);
    if (!(worst < 1e-3)) fprintf(stderr, "  a tone of 9000 Hz from 48000 to 24000 samples a second is off by %g\n", worst);
    free(y);

    /* going down: what the lower rate cannot hold is taken out, the rest stays */
    for (int i = 0; i < 2 * N; i++) x[i] = (float)(0.4 * sin(2 * PI * 1000.0 * i / 48000.0) + 0.4 * sin(2 * PI * 15000.0 * i / 48000.0));
    y = an_resample(x, 2 * N, 48000, 24000, &m);
    CHECK(y && m == N);
    worst = 0;
    for (size_t j = 200; y && j + 200 < m; j++) {
        double miss = fabs(y[j] - 0.4 * sin(2 * PI * 1000.0 * (double)j / 24000.0));
        worst = miss > worst ? miss : worst;
    }
    CHECK(worst < 1e-3);
    free(y);

    /* rates with little in common, and so many places between two samples that no table of them is kept */
    for (int i = 0; i < N; i++) x[i] = (float)(0.5 * sin(2 * PI * 300.0 * i / 22050.0));
    y = an_resample(x, N, 22050, 24000, &m);
    CHECK(y && m == (size_t)((long long)N * 24000 / 22050));
    worst = 0;
    for (size_t j = 200; y && j + 200 < m; j++) {
        double miss = fabs(y[j] - 0.5 * sin(2 * PI * 300.0 * (double)j / 24000.0));
        worst = miss > worst ? miss : worst;
    }
    CHECK(worst < 1e-4);
    free(y);
    for (int i = 0; i < 2 * N; i++) x[i] = (float)(0.5 * sin(2 * PI * 300.0 * i / 200003.0));
    y = an_resample(x, 2 * N, 200003, 24000, &m);
    CHECK(y && m == (size_t)((long long)2 * N * 24000 / 200003));
    worst = 0;
    for (size_t j = 100; y && j + 100 < m; j++) {
        double miss = fabs(y[j] - 0.5 * sin(2 * PI * 300.0 * (double)j / 24000.0));
        worst = miss > worst ? miss : worst;
    }
    CHECK(m > 300 && worst < 1e-4);
    free(y);

    /* the same rate: the same sound; nothing: nothing */
    y = an_resample(x, N, 24000, 24000, &m);
    CHECK(y && m == N && memcmp(x, y, N * sizeof(float)) == 0);
    free(y);
    y = an_resample(x, 0, 16000, 24000, &m);
    CHECK(y && m == 0);
    free(y);
    CHECK(an_resample(x, N, 0, 24000, &m) == NULL);
    free(x);
}

int main(void)
{
    float *voice = (float *)malloc(LOUD_SAMPLES * sizeof(float));
    if (!voice) return 2;
    tests_sound(voice, LOUD_SAMPLES, 120, 37, 3);
    loud(voice);
    features(voice);
    files();
    rates();
    free(voice);
    return t_report("sound");
}
