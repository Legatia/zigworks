/* Sound as samples. See sound.h. */
#include "sound.h"

#include "files.h"

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define PI 3.14159265358979323846
#define FAR 1000.0f /* a sample of a floating-point file is not further from 0 than this */

static void *fail(char *err, size_t errlen, const char *msg)
{
    if (err && errlen) snprintf(err, errlen, "%s", msg);
    return NULL;
}

/* ---------- files -------------------------------------------------------- */

static unsigned rd16(const unsigned char *p) { return (unsigned)p[0] | (unsigned)p[1] << 8; }
static uint32_t rd32(const unsigned char *p) { return (uint32_t)rd16(p) | (uint32_t)rd16(p + 2) << 16; }

float *an_wav_parse(const unsigned char *b, size_t len, size_t *n, long *rate, char *err, size_t errlen)
{
    size_t at = 12, data_at = 0, data_len = 0, frames;
    unsigned kind = 0, channels = 0, bits = 0, width;
    uint32_t per_second = 0;
    float *x;
    if (len < 12 || memcmp(b, "RIFF", 4) != 0 || memcmp(b + 8, "WAVE", 4) != 0) return (float *)fail(err, errlen, "not a WAV file");
    while (len - at >= 8) {
        uint32_t size = rd32(b + at + 4);
        const unsigned char *body = b + at + 8;
        size_t room = len - at - 8, has = size < room ? size : room;
        if (memcmp(b + at, "fmt ", 4) == 0 && has >= 16) {
            kind = rd16(body), channels = rd16(body + 2), per_second = rd32(body + 4), bits = rd16(body + 14);
            if (kind == 0xFFFE && has >= 26) kind = rd16(body + 24); /* the long form: what it is stands further on */
        } else if (memcmp(b + at, "data", 4) == 0 && !data_at) {
            data_at = at + 8, data_len = has; /* a length that says more than is there: a file cut short, or written as it came */
        }
        if (size > room) break;
        at += 8 + (size_t)size + (size & 1);
        if (at > len) break;
    }
    width = bits / 8;
    if (!data_at || !channels) return (float *)fail(err, errlen, "not a WAV file");
    if (!((kind == 1 && (bits == 8 || bits == 16 || bits == 24 || bits == 32)) || (kind == 3 && bits == 32)) || channels > 64 || per_second < 1000 ||
        per_second > 768000)
        return (float *)fail(err, errlen, "a WAV file of a kind this does not read: it takes whole numbers of 8 to 32 bits and 32-bit floating point");
    frames = data_len / ((size_t)width * channels);
    if (frames < 1) return (float *)fail(err, errlen, "a WAV file with no sound in it");
    x = (float *)malloc(frames * sizeof(float));
    if (!x) return (float *)fail(err, errlen, "out of memory");
    for (size_t i = 0; i < frames; i++) {
        double sum = 0;
        for (unsigned c = 0; c < channels; c++) {
            const unsigned char *p = b + data_at + (i * channels + c) * width;
            if (kind == 3) {
                float f;
                uint32_t u = rd32(p);
                memcpy(&f, &u, 4);
                /* full scale is 1. A number far beyond it, or without end, is not sound,
                 * and no arithmetic is done with it; what is no number counts as silence */
                if (f > FAR || f < -FAR) {
                    free(x);
                    return (float *)fail(err, errlen, "a WAV file whose numbers are not those of sound: full scale is 1, and one of them is beyond 1000");
                }
                sum += f == f ? f : 0;
            } else if (bits == 8) sum += ((int)p[0] - 128) / 128.0;
            else if (bits == 16) sum += (int16_t)(uint16_t)rd16(p) / 32768.0;
            else if (bits == 24) sum += (int32_t)((uint32_t)rd16(p) << 8 | (uint32_t)p[2] << 24) / 2147483648.0;
            else sum += (int32_t)rd32(p) / 2147483648.0;
        }
        x[i] = (float)(sum / channels);
    }
    *n = frames, *rate = (long)per_second;
    return x;
}

float *an_wav_read(const char *path, size_t *n, long *rate, char *err, size_t errlen)
{
    FILE *f = an_fopen(path, "rb");
    unsigned char *b = NULL;
    size_t len = 0, cap = 0;
    float *x = NULL;
    char why[200] = "";
    if (!f) {
        if (err && errlen) snprintf(err, errlen, "%.300s could not be opened", path);
        return NULL;
    }
    for (;;) {
        size_t got;
        if (len == cap) {
            size_t more = cap ? cap * 2 : (size_t)1 << 20;
            unsigned char *nb = more <= ((size_t)1 << 30) ? (unsigned char *)realloc(b, more) : NULL;
            if (!nb) {
                snprintf(why, sizeof(why), more > ((size_t)1 << 30) ? "longer than this reads: a gigabyte" : "out of memory");
                break;
            }
            b = nb, cap = more;
        }
        got = fread(b + len, 1, cap - len, f);
        len += got;
        if (got == 0) break;
    }
    if (!why[0] && ferror(f)) snprintf(why, sizeof(why), "could not be read");
    fclose(f);
    if (!why[0]) x = an_wav_parse(b, len, n, rate, why, sizeof(why));
    free(b);
    if (!x && err && errlen) snprintf(err, errlen, "%.300s: %s", path, why);
    return x;
}

float *an_wav_read_at(const char *path, long rate, size_t *n, char *err, size_t errlen)
{
    long has = 0;
    float *x = an_wav_read(path, n, &has, err, errlen), *y;
    if (!x || has == rate) return x;
    y = an_resample(x, *n, has, rate, n);
    free(x);
    if (!y && err && errlen) snprintf(err, errlen, "%.300s: out of memory", path);
    return y;
}

int an_wav_write(const char *path, const float *x, size_t n, long rate)
{
    size_t bytes = n * 2;
    unsigned char *b;
    int rc;
    if (n > 0x7fffff00u / 2 || rate < 1) return -1;
    b = (unsigned char *)malloc(44 + bytes);
    if (!b) return -1;
#define PUT32(at, v) (b[at] = (unsigned char)((v) & 255), b[(at) + 1] = (unsigned char)((v) >> 8 & 255), b[(at) + 2] = (unsigned char)((v) >> 16 & 255), b[(at) + 3] = (unsigned char)((v) >> 24 & 255))
    memcpy(b, "RIFF", 4);
    PUT32(4, (uint32_t)(36 + bytes));
    memcpy(b + 8, "WAVEfmt ", 8);
    PUT32(16, (uint32_t)16);
    b[20] = 1, b[21] = 0, b[22] = 1, b[23] = 0; /* whole numbers, one channel */
    PUT32(24, (uint32_t)rate);
    PUT32(28, (uint32_t)rate * 2);
    b[32] = 2, b[33] = 0, b[34] = 16, b[35] = 0;
    memcpy(b + 36, "data", 4);
    PUT32(40, (uint32_t)bytes);
#undef PUT32
    for (size_t i = 0; i < n; i++) {
        double v = x[i] == x[i] ? (double)x[i] : 0.0;
        unsigned s = (unsigned)(int)rint((v > 1 ? 1 : v < -1 ? -1 : v) * 32767.0) & 0xFFFFu;
        b[44 + 2 * i] = (unsigned char)(s & 255), b[45 + 2 * i] = (unsigned char)(s >> 8);
    }
    rc = an_write_whole(path, (const char *)b, 44 + bytes);
    free(b);
    return rc;
}

/* ---------- another rate -------------------------------------------------
 * Each new sample is a weighted mean of the old ones around its place: the
 * weights of a low-pass, cut off after 32 crossings on either side by a
 * Kaiser window. The low-pass ends a little below half the lower of the two
 * rates, so that what it lets through in part lies below that half. */

#define CROSSINGS 32.0
#define ROLLOFF 0.95
#define KAISER 9.0

static double bessel0(double x)
{
    double sum = 1, term = 1;
    for (int k = 1; k < 80; k++) {
        term *= (x / (2 * k)) * (x / (2 * k));
        sum += term;
        if (term < sum * 1e-17) break;
    }
    return sum;
}

/* The weight of an old sample x places away, places counted in old samples. */
static double tap(double x, double cut, double half, double i0)
{
    double r = x / half, d = x * cut;
    if (r <= -1 || r >= 1) return 0;
    return (fabs(d) < 1e-12 ? 1.0 : sin(PI * d) / (PI * d)) * bessel0(KAISER * sqrt(1 - r * r)) / i0;
}

static long long gcd(long long a, long long b)
{
    while (b) {
        long long t = a % b;
        a = b, b = t;
    }
    return a;
}

float *an_resample(const float *x, size_t n, long from, long to, size_t *out_n)
{
    double cut, half, i0, *table = NULL;
    long long g, phases;
    long reach, taps;
    size_t m;
    float *y;
    if (from < 1 || to < 1) return NULL;
    g = gcd(from, to), phases = to / g;
    cut = ROLLOFF * (to < from ? (double)to / (double)from : 1.0);
    half = CROSSINGS / cut;
    reach = (long)ceil(half), taps = 2 * reach + 2;
    i0 = bessel0(KAISER);
    m = (size_t)(((unsigned long long)n * (unsigned long long)to) / (unsigned long long)from);
    y = (float *)malloc((m ? m : 1) * sizeof(float));
    if (!y) return NULL;
    *out_n = m;
    if (from == to) {
        memcpy(y, x, m * sizeof(float));
        return y;
    }
    /* A new sample lies at one of to / gcd places between two old ones: the
     * weights for each place are worked out once, unless there are too many. */
    if (phases * taps <= ((long long)1 << 23)) table = (double *)malloc((size_t)(phases * taps) * sizeof(double));
    if (table)
        for (long long p = 0; p < phases; p++) {
            double frac = (double)(p * g) / (double)to, sum = 0, *w = table + p * taps;
            for (long d = 0; d < taps; d++) sum += w[d] = tap(frac - (double)(d - reach), cut, half, i0);
            for (long d = 0; d < taps; d++) w[d] /= sum;
        }
    for (size_t j = 0; j < m; j++) {
        unsigned long long whole = (unsigned long long)j * (unsigned long long)from;
        long long q = (long long)(whole / (unsigned long long)to), rest = (long long)(whole % (unsigned long long)to);
        double sum = 0;
        if (table) {
            const double *w = table + (rest / g) * taps;
            for (long d = 0; d < taps; d++) {
                long long i = q + d - reach;
                if (i >= 0 && (unsigned long long)i < n) sum += w[d] * (double)x[i];
            }
        } else {
            double frac = (double)rest / (double)to, weights = 0;
            for (long d = 0; d < taps; d++) {
                long long i = q + d - reach;
                double w = tap(frac - (double)(d - reach), cut, half, i0);
                weights += w;
                if (i >= 0 && (unsigned long long)i < n) sum += w * (double)x[i];
            }
            sum /= weights;
        }
        y[j] = (float)sum;
    }
    free(table);
    return y;
}

/* ---------- how loud ------------------------------------------------------ */

/* One of the two filters of the measurement, over y in place. */
static void two_pole(double *y, size_t n, const double b[3], const double a[2])
{
    double z1 = 0, z2 = 0;
    for (size_t i = 0; i < n; i++) {
        double v = y[i], o = b[0] * v + z1;
        z1 = b[1] * v - a[0] * o + z2;
        z2 = b[2] * v - a[1] * o;
        y[i] = o;
    }
}

static void weighting(long rate, double *y, size_t n)
{
    /* a shelf that lifts what is high, then a pass that drops what is very low */
    static const double GAIN[2] = {4.0, 0.0}, FC[2] = {1500.0, 38.0};
    const double q[2] = {1 / sqrt(2.0), 0.5};
    for (int k = 0; k < 2; k++) {
        double A = pow(10.0, GAIN[k] / 40.0), w0 = 2.0 * PI * (FC[k] / (double)rate), alpha = sin(w0) / (2.0 * q[k]), c = cos(w0);
        double b0, b1, b2, a0, a1, a2, b[3], a[2];
        if (k == 0) {
            b0 = A * ((A + 1) + (A - 1) * c + 2 * sqrt(A) * alpha);
            b1 = -2 * A * ((A - 1) + (A + 1) * c);
            b2 = A * ((A + 1) + (A - 1) * c - 2 * sqrt(A) * alpha);
            a0 = (A + 1) - (A - 1) * c + 2 * sqrt(A) * alpha;
            a1 = 2 * ((A - 1) - (A + 1) * c);
            a2 = (A + 1) - (A - 1) * c - 2 * sqrt(A) * alpha;
        } else {
            b0 = (1 + c) / 2;
            b1 = -(1 + c);
            b2 = (1 + c) / 2;
            a0 = 1 + alpha;
            a1 = -2 * c;
            a2 = 1 - alpha;
        }
        b[0] = b0 / a0, b[1] = b1 / a0, b[2] = b2 / a0, a[0] = a1 / a0, a[1] = a2 / a0;
        two_pole(y, n, b, a);
    }
}

/* Of n samples, of which the first `have` are x and the rest silence. */
static double measure(const float *x, size_t have, size_t n, long rate)
{
    const double block = 0.400, step = 0.25;
    double *y = (double *)malloc((n ? n : 1) * sizeof(double)), *z, seconds = (double)n / (double)rate, mean = 0, rel, result;
    long blocks;
    int kept = 0;
    if (!y) return NAN;
    if (n < (size_t)(block * (double)rate)) { /* less than one block: nothing to measure */
        free(y);
        return -HUGE_VAL;
    }
    for (size_t i = 0; i < n; i++) y[i] = i < have ? (double)x[i] : 0.0;
    weighting(rate, y, n);
    blocks = (long)(rint((seconds - block) / (block * step)) + 1);
    if (blocks < 1) {
        free(y);
        return -HUGE_VAL;
    }
    z = (double *)malloc((size_t)blocks * sizeof(double));
    if (!z) {
        free(y);
        return NAN;
    }
    for (long j = 0; j < blocks; j++) {
        size_t lo = (size_t)(block * ((double)j * step) * (double)rate), hi = (size_t)(block * ((double)j * step + 1) * (double)rate);
        double sum = 0;
        for (size_t i = lo; i < hi && i < n; i++) sum += y[i] * y[i];
        z[j] = (1.0 / (block * (double)rate)) * sum;
    }
    free(y);
    /* blocks that are all but silent do not count, and then those far below the rest */
    for (long j = 0; j < blocks; j++)
        if (-0.691 + 10.0 * log10(z[j]) >= -70.0) mean += z[j], kept++;
    if (!kept) {
        free(z);
        return -HUGE_VAL;
    }
    rel = -0.691 + 10.0 * log10(mean / kept) - 10.0;
    mean = 0, kept = 0;
    for (long j = 0; j < blocks; j++) {
        double each = -0.691 + 10.0 * log10(z[j]);
        if (each > rel && each > -70.0) mean += z[j], kept++;
    }
    result = kept ? -0.691 + 10.0 * log10(mean / kept) : -HUGE_VAL;
    free(z);
    return result;
}

double an_loud_measure(const float *x, size_t n, long rate) { return rate > 0 ? measure(x, n, n, rate) : -HUGE_VAL; }

int an_loud_level(float *x, size_t n, long rate)
{
    const double target = -18.0, peak = -1.0;
    size_t least = rate > 0 ? (size_t)(0.400 * (double)rate) : 0;
    double now, gain, top = 0, limit = pow(10.0, peak / 20.0);
    if (rate < 1 || n == 0) return 0;
    now = measure(x, n, n < least ? least : n, rate);
    if (now != now) return -1;
    gain = now > -HUGE_VAL && now < HUGE_VAL ? pow(10.0, (target - now) / 20.0) : 1.0;
    for (size_t i = 0; i < n; i++) {
        double v = fabs((double)x[i] * gain);
        if (v > top) top = v;
    }
    if (top > limit) gain *= limit / top;
    for (size_t i = 0; i < n; i++) x[i] = (float)((double)x[i] * gain);
    return 0;
}

/* ---------- how bright: where the middle of the spectrum lies -------------- */

/* In place, n a power of two. cs holds cos and sin of 2 pi k / n for k below n / 2. */
static void fft(double *re, double *im, size_t n, const double *cs, int back)
{
    for (size_t i = 1, j = 0; i < n; i++) {
        size_t bit = n >> 1;
        for (; j & bit; bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            double t = re[i];
            re[i] = re[j], re[j] = t;
            t = im[i], im[i] = im[j], im[j] = t;
        }
    }
    for (size_t len = 2; len <= n; len <<= 1) {
        size_t half = len / 2, stride = n / len;
        for (size_t i = 0; i < n; i += len)
            for (size_t k = 0; k < half; k++) {
                double c = cs[2 * k * stride], s = back ? cs[2 * k * stride + 1] : -cs[2 * k * stride + 1];
                double xr = re[i + k + half] * c - im[i + k + half] * s, xi = re[i + k + half] * s + im[i + k + half] * c;
                re[i + k + half] = re[i + k] - xr, im[i + k + half] = im[i + k] - xi;
                re[i + k] += xr, im[i + k] += xi;
            }
    }
}

/* Sum of f * |X(f)| and of |X(f)| over the n / 2 + 1 frequencies of n samples,
 * f running from 0 to 1. For any n, by way of a longer transform whose length
 * is a power of two (Bluestein). Returns 0 or -1. */
static int spectrum_sums(const float *x, size_t n, double *weighted, double *total)
{
    size_t m = 1, bins = n / 2 + 1;
    double *buf, *ar, *ai, *br, *bi, *wr, *wi, *cs;
    while (m < 2 * n - 1) m <<= 1;
    buf = (double *)malloc((4 * m + 2 * n + m) * sizeof(double));
    if (!buf) return -1;
    ar = buf, ai = ar + m, br = ai + m, bi = br + m, wr = bi + m, wi = wr + n, cs = wi + n;
    for (size_t k = 0; k < m / 2; k++) cs[2 * k] = cos(2 * PI * (double)k / (double)m), cs[2 * k + 1] = sin(2 * PI * (double)k / (double)m);
    for (size_t i = 0; i < n; i++) {
        /* i * i can be large: only what is left of it after 2 n turns counts */
        double angle = PI * (double)((unsigned long long)i * i % (2 * (unsigned long long)n)) / (double)n;
        wr[i] = cos(angle), wi[i] = sin(angle);
    }
    memset(buf, 0, 4 * m * sizeof(double));
    for (size_t i = 0; i < n; i++) {
        ar[i] = (double)x[i] * wr[i], ai[i] = -(double)x[i] * wi[i];
        br[i] = wr[i], bi[i] = wi[i];
        if (i) br[m - i] = wr[i], bi[m - i] = wi[i];
    }
    fft(ar, ai, m, cs, 0);
    fft(br, bi, m, cs, 0);
    for (size_t i = 0; i < m; i++) {
        double r = ar[i] * br[i] - ai[i] * bi[i], im = ar[i] * bi[i] + ai[i] * br[i];
        ar[i] = r, ai[i] = im;
    }
    fft(ar, ai, m, cs, 1);
    *weighted = 0, *total = 0;
    for (size_t k = 0; k < bins; k++) {
        double r = (ar[k] * wr[k] + ai[k] * wi[k]) / (double)m, im = (ai[k] * wr[k] - ar[k] * wi[k]) / (double)m, mag = sqrt(r * r + im * im);
        *total += mag;
        *weighted += (bins > 1 ? (double)k / (double)(bins - 1) : 0.0) * mag;
    }
    free(buf);
    return 0;
}

/* ---------- how high -------------------------------------------------------
 * For every 400 samples, 160 apart: the distance at which the stretch looks
 * most like itself, between that of 600 Hz and that of 75 Hz. A stretch that
 * looks little like itself at any distance counts as 75. */

static double mean_pitch(const float *x, size_t n, long rate)
{
    enum { FRAME = 400, HOP = 160 };
    const double low = 75.0, high = 600.0, threshold = 0.3;
    size_t padded = n + (FRAME - n % HOP) % HOP;
    long count = padded >= FRAME ? (long)((padded - FRAME) / HOP + 1) : 0;
    int lo = (int)((double)rate / high), hi = (int)((double)rate / low);
    float window[FRAME], w[FRAME];
    double sum = 0;
    if (lo < 1) lo = 1;
    if (hi > FRAME) hi = FRAME;
    if (count < 1 || hi <= lo) return low;
    for (int i = 0; i < FRAME; i++) window[i] = (float)(0.5 - 0.5 * cos(2.0 * PI * i / FRAME));
    for (long f = 0; f < count; f++) {
        double ac0 = 0, best = 0, around[3] = {0, 0, 0}, delta, period, pitch;
        int peak = lo, at;
        for (int i = 0; i < FRAME; i++) {
            size_t s = (size_t)f * HOP + (size_t)i;
            w[i] = (s < n ? x[s] : 0.0f) * window[i];
            ac0 += (double)w[i] * w[i];
        }
        for (int lag = lo; lag < hi; lag++) {
            double v = 0;
            for (int i = 0; i + lag < FRAME; i++) v += (double)w[i] * w[i + lag];
            if (lag == lo || v > best) best = v, peak = lag;
        }
        at = peak < 1 ? 1 : peak > FRAME - 2 ? FRAME - 2 : peak;
        for (int k = 0; k < 3; k++) {
            int lag = at - 1 + k;
            double v = 0;
            for (int i = 0; i + lag < FRAME; i++) v += (double)w[i] * w[i + lag];
            around[k] = v;
        }
        delta = peak > 0 && peak < FRAME - 1 ? 0.5 * (around[0] - around[2]) / (around[0] - 2 * around[1] + around[2] + 1e-8) : 0.0;
        period = ((double)peak + delta) / (double)rate;
        pitch = period > 0 ? 1.0 / period : 0.0;
        if (!(best / (ac0 + 1e-8) > threshold)) pitch = 0.0;
        sum += pitch < low ? low : pitch > high ? high : pitch;
    }
    return sum / (double)count;
}

/* A share as a whole number from 0 to 100, whatever it is given. */
static int hundredths(double share)
{
    return share > 0 ? share < 1 ? (int)rint(share * 100) : 100 : 0;
}

int an_sound_features(const float *x, size_t n, long rate, int *energy, int *centroid, int *pitch)
{
    double squares = 0, weighted, total, p;
    *energy = *centroid = *pitch = 0;
    if (n == 0 || rate < 1) return 0;
    for (size_t i = 0; i < n; i++) {
        if (!(x[i] == x[i]) || x[i] > 3.0e38f || x[i] < -3.0e38f) return 0;
        squares += (double)x[i] * x[i];
    }
    if (spectrum_sums(x, n, &weighted, &total) != 0) return -1;
    p = (mean_pitch(x, n, rate) - 75.0) / (600.0 - 75.0);
    /* each from 0 to 100: a sound above full scale is as loud as the scale goes */
    *energy = hundredths((double)(float)sqrt(squares / (double)n));
    *centroid = hundredths(weighted / (total + 1e-10));
    *pitch = hundredths(p);
    return 0;
}
