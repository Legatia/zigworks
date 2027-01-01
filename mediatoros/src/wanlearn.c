/* Internal: a lesson for the engine in wan.c. Clips and their texts come
 * made ready in files (the picture coder's and the text reader's work, which
 * is another program's so far: scripts/video); this reads them, refuses what
 * is laid out another way than it would be read, draws for every step a clip,
 * a time and a noise, holds the last clips back to measure with, and writes
 * the adapter as it goes. `mediatoros finetune --wan` and the tool
 * tests/wan_time.c both go through it. */
#include "wanlearn.h"

#include "files.h"
#include "mediatoros/caps.h"

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>


/* Where the numbers begin in a file NumPy wrote (.npy), 0 in any other
 * file, and -1 in a NumPy file whose numbers are not 32-bit ones in the
 * order they are written here: those would be read as nonsense. */
static long numpy_head(FILE *f, an_wl_layout *as)
{
    unsigned char lead[12];
    char head[4096], *p;
    size_t len, at;
    as->n = 0;
    if (fread(lead, 1, 10, f) != 10 || memcmp(lead, "\x93NUMPY", 6) != 0) return 0;
    if (lead[6] == 1) len = (size_t)lead[8] | (size_t)lead[9] << 8, at = 10;
    else {
        if (fread(lead + 10, 1, 2, f) != 2 || lead[11]) return -1;
        len = (size_t)lead[8] | (size_t)lead[9] << 8 | (size_t)lead[10] << 16, at = 12;
    }
    if (len == 0 || len >= sizeof(head) || fread(head, 1, len, f) != len) return -1;
    head[len] = '\0';
    if (!strstr(head, "'descr': '<f4'") || !strstr(head, "'fortran_order': False") || !(p = strstr(head, "'shape': ("))) return -1;
    for (p += 10; *p != ')';) {
        char *end = p;
        unsigned long long side = 0;
        while (*p == ' ' || *p == ',') p++;
        if (*p == ')') break;
        side = strtoull(p, &end, 10);
        if (end == p || as->n == AN_WL_SIDES) return -1;
        as->side[as->n++] = (size_t)side, p = end;
    }
    return (long)(at + len);
}

const char *an_wl_sides(const an_wl_layout *as, char *out, size_t cap)
{
    size_t at = 0;
    out[0] = '\0';
    for (int i = 0; i < as->n && at + 1 < cap; i++) {
        int more = snprintf(out + at, cap - at, "%s%zu", i ? ", " : "(", as->side[i]);
        at += more > 0 ? (size_t)more : 0;
    }
    if (as->n && at + 1 < cap) snprintf(out + at, cap - at, ")");
    return out;
}

int an_wl_ends_in(const an_wl_layout *as, size_t a, size_t b)
{
    return as->n < 2 || (as->side[as->n - 1] == b && (a == 0 || as->side[as->n - 2] == a));
}

float *an_wl_numbers(const char *path, size_t *count, an_wl_layout *as)
{
    FILE *f = an_fopen(path, "rb");
    size_t room = 1 << 16, n = 0, got = 0, said = 1;
    long from = f ? numpy_head(f, as) : (as->n = 0);
    float *v = f && from >= 0 && fseek(f, from, SEEK_SET) == 0 ? (float *)malloc(room * sizeof(float)) : NULL;
    while (v && (got = fread(v + n, sizeof(float), room - n, f)) > 0) {
        n += got;
        if (n == room) {
            float *more = (float *)realloc(v, 2 * room * sizeof(float));
            if (!more) free(v);
            v = more, room *= 2;
        }
    }
    if (f && ferror(f)) free(v), v = NULL;
    if (f) fclose(f);
    for (int i = 0; i < as->n; i++) said *= as->side[i];
    if (v && as->n && said != n) free(v), v = NULL;
    *count = n;
    return v;
}

/* SplitMix64: the chance of a lesson, which is its own and nobody else's. */
static uint64_t chance(uint64_t *state)
{
    uint64_t z = (*state += 0x9e3779b97f4a7c15ull);
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ull;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebull;
    return z ^ (z >> 31);
}

/* By Box and Muller's way. */
void an_wl_bells(float *out, size_t n, uint64_t seed)
{
    uint64_t state = seed;
    for (size_t i = 0; i < n; i += 2) {
        double u = ((double)(chance(&state) >> 11) + 1.0) / 9007199254740993.0, v = (double)(chance(&state) >> 11) / 9007199254740992.0;
        double r = sqrt(-2.0 * log(u));
        out[i] = (float)(r * cos(6.28318530717958647692 * v));
        if (i + 1 < n) out[i + 1] = (float)(r * sin(6.28318530717958647692 * v));
    }
}

/* The loss on the clips held back, with noises that are the same whenever
 * it is asked: at four times where the clip still shows through the noise,
 * and four times where there is nothing but noise. The second is the one
 * that tells what the text has come to mean: with nothing to see, all the
 * model has to go by is the text. With more than one clip held back, each
 * one's two losses are printed too, and what is handed back is their mean. `a_text` is how many numbers the text of
 * one clip has in `texts`, when each clip has its own, and 0 when one is for
 * all. */
static int held_loss(an_wan *w, an_wan_sample s, const float *clips, size_t count, const float *texts, size_t a_text, int first, int n, float *noise,
                     double *through, double *blind)
{
    static const double TIMES[8] = {0.2, 0.45, 0.7, 0.95, 1, 1, 1, 1};
    double sum[2] = {0, 0};
    for (int k = 0; k < n; k++) {
        double one[2] = {0, 0};
        for (int t = 0; t < 8; t++) {
            double loss = 0;
            an_wl_bells(noise, count, 0x68656c64ull + (uint64_t)(k * 8 + t));
            s.clean = clips + (size_t)(first + k) * count, s.noise = noise, s.t = TIMES[t];
            s.text = texts + (size_t)(first + k) * a_text;
            if (an_wan_loss(w, &s, &loss) != 0) return -1;
            one[t / 4] += loss;
        }
        sum[0] += one[0], sum[1] += one[1];
        if (n > 1) printf("  clip %d of the file: %.4f where it shows through the noise, %.4f from noise alone\n", first + k + 1, one[0] / 4, one[1] / 4);
    }
    *through = sum[0] / (4.0 * n), *blind = sum[1] / (4.0 * n);
    return 0;
}

double an_wl_shifted(double u, double shift) { return shift * u / (1.0 + (shift - 1.0) * u); }

/* A side as a file says it, for the engine: more than any clip has stays more
 * than any clip has, and the engine says so. */
static int side_of(size_t side) { return side > 1000000 ? 1000000 : (int)side; }

int an_wl_learn(const an_wan_opts *opts, const an_wl_lesson *l, double before[2], double after[2], char *why, size_t cap)
{
    an_wan_opts o = *opts;
    uint64_t state;
    enum { SHIFT = 3, KEEP_EVERY = 50 };
    an_wan_sample s;
    size_t n_clips = 0, n_text = 0, count = 0, wide = 0, rows = 0, a_text = 0;
    an_wl_layout how_clips, how_text;
    float *clips = an_wl_numbers(l->clips, &n_clips, &how_clips), *text = an_wl_numbers(l->text, &n_text, &how_text), *noise = NULL;
    char sides[160];
    an_wan *w = NULL;
    double t0, sum = 0;
    int bad = !clips || !text, many = 0, shown = 0, each = l->each, as_said = opts->frames == 0;
    long done = 0; /* steps of the run this one goes on from */
    o.seed = (uint32_t)l->seed;
    before[0] = before[1] = after[0] = after[1] = 0;
    snprintf(why, cap, "%s could not be read as numbers of 32 bits", clips ? l->text : l->clips);
    if (!bad && as_said) {
        /* the clips' size as their file says it */
        const size_t *side = how_clips.side;
        int n = how_clips.n;
        if (n != 4 && n != 5) {
            snprintf(why, cap, "%s does not say how its clips are laid out: it has to be a file as NumPy writes it, of (clips, numbers to a place, frames, rows, "
                               "columns), or without the frames for single pictures", l->clips);
            bad = 1;
        } else o.frames = n == 5 ? side_of(side[2]) : 1, o.height = side_of(side[n - 2]), o.width = side_of(side[n - 1]);
    }
    if (!bad && !(w = an_wan_open(&o, why, cap))) bad = 1;
    if (!bad && as_said && how_clips.side[1] != (size_t)an_wan_channels(w)) {
        snprintf(why, cap, "%s is laid out as %s: %zu numbers to a place, where this model's picture coder gives %d", l->clips,
                 an_wl_sides(&how_clips, sides, sizeof(sides)), how_clips.side[1], an_wan_channels(w));
        bad = 1;
    }
    if (!bad) {
        count = (size_t)an_wan_channels(w) * (size_t)o.frames * (size_t)o.height * (size_t)o.width;
        wide = (size_t)an_wan_text_width(w);
        many = (int)(n_clips / count);
        if (each < 0) {
            /* as the texts' file says: one for each clip where it holds as many as there are clips, and more than one */
            if (how_text.n == 3 && how_text.side[0] == (size_t)many && many > 1) each = side_of(how_text.side[1]);
            else if (how_text.n == 3 && how_text.side[0] != 1) {
                snprintf(why, cap, "%s holds %zu texts for %d clips: one for all of them or one for each is needed", l->text, how_text.side[0], many);
                bad = 1, each = 0;
            } else each = 0;
        }
        shown = many - l->held;
        rows = each ? (size_t)each : n_text / wide;
        a_text = each ? rows * wide : 0;
        if (bad) {
            /* said above */
        } else if (each > AN_WL_TEXT_ROWS) {
            snprintf(why, cap, "%s has %d rows to a text, where %d are the most", l->text, each, (int)AN_WL_TEXT_ROWS);
            bad = 1;
        } else if (n_clips == 0 || n_clips % count || shown < 1) {
            snprintf(why, cap, "%s is not whole clips of %zu numbers with at least one to learn from besides the %d held back", l->clips, count, l->held);
            bad = 1;
        } else if (each && n_text != (size_t)many * a_text) {
            snprintf(why, cap, "%s is not a text of %d rows of %zu numbers for each of the %d clips", l->text, each, wide, many);
            bad = 1;
        } else if (!each && (n_text == 0 || n_text % wide || rows > AN_WL_TEXT_ROWS)) {
            snprintf(why, cap, "%s is not rows of %zu numbers, %d at most", l->text, wide, (int)AN_WL_TEXT_ROWS);
            bad = 1;
        } else if (!an_wl_ends_in(&how_clips, (size_t)o.height, (size_t)o.width)) {
            /* the count can be right and the numbers still lie another way: they would be read as nonsense */
            snprintf(why, cap, "%s is laid out as %s, where clips of %d rows and %d columns end in (%d, %d)", l->clips,
                     an_wl_sides(&how_clips, sides, sizeof(sides)), o.height, o.width, o.height, o.width);
            bad = 1;
        } else if (!an_wl_ends_in(&how_text, (size_t)each, wide) && each) {
            snprintf(why, cap, "%s is laid out as %s, where a text of %d rows for each clip ends in (%d, %zu)", l->text,
                     an_wl_sides(&how_text, sides, sizeof(sides)), each, each, wide);
            bad = 1;
        } else if (!an_wl_ends_in(&how_text, 0, wide)) {
            snprintf(why, cap, "%s is laid out as %s, where rows of text end in (%zu)", l->text, an_wl_sides(&how_text, sides, sizeof(sides)), wide);
            bad = 1;
        }
    }
    if (!bad && !(noise = (float *)malloc(count * sizeof(float)))) {
        snprintf(why, cap, "out of memory");
        bad = 1;
    }
    if (!bad) snprintf(why, cap, "a loss that is no number");
    s.clean = clips, s.noise = noise, s.frames = o.frames, s.height = o.height, s.width = o.width, s.text = text, s.rows = (int)rows, s.t = 0.5;
    if (!bad) {
        size_t n_p = 0;
        an_wan_numbers(w, &n_p);
        printf("%d clips to learn from and %d held back, %d places each, %s of %d rows; an adapter of rank %d, %.1f million numbers learn\n", shown,
               l->held, o.frames * (o.height / 2) * (o.width / 2), each ? "a text for each" : "one text for all", s.rows, o.rank, (double)n_p / 1e6);
        done = an_wan_steps(w);
        if (an_wan_went_on(w) == 2) printf("going on from %s after %ld steps, with what the optimizer remembered\n", o.from, done);
        if (an_wan_went_on(w) == 1)
            printf("going on from %s alone: %s.optimizer is not there, so the optimizer begins anew and the steps count from 1\n", o.from, o.from);
        if (l->held) bad = held_loss(w, s, clips, count, text, a_text, shown, l->held, noise, &before[0], &before[1]) != 0;
        if (l->held && !bad)
            printf("loss on the clips held back, before: %.4f where they show through the noise, %.4f from noise alone\n", before[0], before[1]);
        fflush(stdout);
    }
    /* the chance of a run that goes on is where the run before left it: so
     * two runs of 300 steps learn what one of 600 does */
    state = 0x6c6561726eull + (uint64_t)l->seed;
    for (long i = 0; i < done; i++) chance(&state), chance(&state), chance(&state);
    t0 = an_now_s();
    for (int i = 0; i < l->steps && !bad; i++) {
        double loss = 0, u = (double)(chance(&state) >> 11) / 9007199254740992.0;
        int k = (int)(chance(&state) % (uint64_t)shown);
        an_wl_bells(noise, count, chance(&state));
        s.clean = clips + (size_t)k * count, s.text = text + (size_t)k * a_text, s.t = an_wl_shifted(u, SHIFT);
        bad = an_wan_step(w, &s, l->rate, &loss) != 0 || !(loss >= 0 && loss < 1e30);
        sum += loss;
        if (!bad && ((i + 1) % 10 == 0 || i + 1 == l->steps)) {
            int since = (i + 1) % 10 ? (i + 1) % 10 : 10;
            printf("step %ld: loss %.4f on average over the last %d, %.1f s a step\n", done + i + 1, sum / since, since, (an_now_s() - t0) / (i + 1));
            sum = 0;
            fflush(stdout);
        }
        if (!bad && ((i + 1) % KEEP_EVERY == 0 || i + 1 == l->steps)) bad = an_wan_save(w) != 0;
    }
    if (!bad && l->held) bad = held_loss(w, s, clips, count, text, a_text, shown, l->held, noise, &after[0], &after[1]) != 0;
    if (bad && w && an_wan_why(w)[0]) snprintf(why, cap, "%s", an_wan_why(w));
    if (!bad && l->held)
        printf("loss on the clips held back, after: %.4f where they show through the noise (before: %.4f), %.4f from noise alone (before: %.4f)\n", after[0],
               before[0], after[1], before[1]);
    if (!bad) printf("the adapter is in %s\n", o.out);
    if (w) an_wan_close(w);
    free(clips), free(text), free(noise);
    return bad ? 1 : 0;
}
