/* Which token comes next, chosen with chance: each rule by itself, their
 * order, and that the draws depend on the seed and on nothing else. The
 * shares are counted over many draws from a fixed seed, so they are the
 * same on every run. */
#include "mediatoros/pick.h"
#include "t.h"

#include <stdlib.h>

enum { DRAWS = 40000 };

/* scores under which token i is drawn with the share s[i] */
static void as_scores(const double *share, int n, float *out)
{
    for (int i = 0; i < n; i++) out[i] = share[i] > 0 ? (float)log(share[i]) : -INFINITY;
}

static void count(const an_pick_opts *o, const float *scores, int n, double *share)
{
    char err[200] = "";
    an_picker *p = an_picker_new(o, n, err, sizeof(err));
    CHECK(p && !err[0]);
    for (int i = 0; i < n; i++) share[i] = 0;
    for (int i = 0; p && i < DRAWS; i++) {
        int t = an_picker_next(p, scores);
        CHECK(t >= 0 && t < n);
        if (t >= 0 && t < n) share[t] += 1.0 / DRAWS;
    }
    an_picker_free(p);
}

static const an_pick_opts PLAIN = {1.0, 0, 0, 1.0, 0.0, 1.0, 7};

static void test_settings(void)
{
    static const struct {
        an_pick_opts o;
        int n;
        const char *says;
    } BAD[] = {
        {{1.0, 0, 0, 1.0, 0.0, 0.0, 1}, 4, "temperature"},  {{1.0, 0, 0, 1.0, 0.0, -1.0, 1}, 4, "temperature"},
        {{1.0, 0, 0, 1.0, 0.0, 100.5, 1}, 4, "temperature"}, {{1.0, 0, -1, 1.0, 0.0, 1.0, 1}, 4, "top-k"},
        {{1.0, 0, 0, 0.0, 0.0, 1.0, 1}, 4, "top-p"},        {{1.0, 0, 0, 1.01, 0.0, 1.0, 1}, 4, "top-p"},
        {{1.0, 0, 0, 1.0, -0.1, 1.0, 1}, 4, "min-p"},       {{1.0, 0, 0, 1.0, 1.1, 1.0, 1}, 4, "min-p"},
        {{0.0, 0, 0, 1.0, 0.0, 1.0, 1}, 4, "repeat rule"},  {{100.5, 0, 0, 1.0, 0.0, 1.0, 1}, 4, "repeat rule"},
        {{1.0, -1, 0, 1.0, 0.0, 1.0, 1}, 4, "0 to 1024"},   {{1.0, 1025, 0, 1.0, 0.0, 1.0, 1}, 4, "0 to 1024"},
        {{1.0, 0, 0, 1.0, 0.0, 1.0, 1}, 0, "nothing to choose from"},
    };
    char err[200];
    for (size_t i = 0; i < sizeof(BAD) / sizeof(BAD[0]); i++) {
        an_picker *p = an_picker_new(&BAD[i].o, BAD[i].n, err, sizeof(err));
        CHECK(!p && strstr(err, BAD[i].says));
        an_picker_free(p);
    }
    double nan = strtod("nan", NULL);
    an_pick_opts o = PLAIN;
    o.temp = nan;
    CHECK(!an_picker_new(&o, 4, err, sizeof(err)) && strstr(err, "temperature"));
    o = PLAIN, o.top_p = nan;
    CHECK(!an_picker_new(&o, 4, err, sizeof(err)) && strstr(err, "top-p"));
    o = PLAIN, o.min_p = nan;
    CHECK(!an_picker_new(&o, 4, err, sizeof(err)) && strstr(err, "min-p"));
    o = PLAIN, o.repeat = nan;
    CHECK(!an_picker_new(&o, 4, err, sizeof(err)) && strstr(err, "repeat rule"));
    CHECK(!an_picker_new(NULL, 4, err, sizeof(err)) && strstr(err, "nothing to choose from"));
    CHECK(!an_picker_new(&BAD[0].o, 4, NULL, 0)); /* no room for a message is no reason to fall over */
    /* the ends of the ranges are in */
    an_pick_opts edge = {100.0, 1024, 1000000, 1.0, 1.0, 100.0, 0};
    an_picker *p = an_picker_new(&edge, 3, err, sizeof(err));
    CHECK(p != NULL);
    an_picker_free(p);
    an_picker_free(NULL);
    CHECK(an_picker_next(NULL, NULL) == -1);
}

static void test_shares(void)
{
    static const double SHARE[4] = {0.1, 0.2, 0.3, 0.4};
    float s[4];
    double got[4];
    as_scores(SHARE, 4, s);

    /* nothing but the draw: the shares the scores stand for */
    count(&PLAIN, s, 4, got);
    for (int i = 0; i < 4; i++) CHECK(fabs(got[i] - SHARE[i]) < 0.01);

    /* a temperature of a half squares them: 1, 4, 9 and 16 in 30 */
    an_pick_opts o = PLAIN;
    o.temp = 0.5;
    count(&o, s, 4, got);
    for (int i = 0; i < 4; i++) CHECK(fabs(got[i] - (i + 1) * (i + 1) / 30.0) < 0.01);
    /* and a high one evens them out */
    o.temp = 100;
    count(&o, s, 4, got);
    for (int i = 0; i < 4; i++) CHECK(fabs(got[i] - 0.25) < 0.012);

    /* top-k: the two highest, in the shares they have between them */
    o = PLAIN, o.top_k = 2;
    count(&o, s, 4, got);
    CHECK(got[0] == 0 && got[1] == 0 && fabs(got[2] - 3 / 7.0) < 0.01 && fabs(got[3] - 4 / 7.0) < 0.01);
    o.top_k = 1;
    count(&o, s, 4, got);
    CHECK(got[3] > 0.999999);
    o.top_k = 4; /* as many as there are, and more than there are, is all */
    count(&o, s, 4, got);
    for (int i = 0; i < 4; i++) CHECK(fabs(got[i] - SHARE[i]) < 0.01);
    o.top_k = 9;
    count(&o, s, 4, got);
    for (int i = 0; i < 4; i++) CHECK(fabs(got[i] - SHARE[i]) < 0.01);

    /* top-p: the most likely until they make up the share. 0.4 and 0.3 make 0.7 */
    o = PLAIN, o.top_p = 0.65;
    count(&o, s, 4, got);
    CHECK(got[0] == 0 && got[1] == 0 && fabs(got[2] - 3 / 7.0) < 0.01 && fabs(got[3] - 4 / 7.0) < 0.01);
    o.top_p = 0.75; /* takes the third */
    count(&o, s, 4, got);
    CHECK(got[0] == 0 && fabs(got[1] - 2 / 9.0) < 0.01 && fabs(got[2] - 3 / 9.0) < 0.01 && fabs(got[3] - 4 / 9.0) < 0.01);
    o.top_p = 0.3; /* the first alone is enough */
    count(&o, s, 4, got);
    CHECK(got[3] > 0.999999);
    o.top_p = 0.95; /* all four */
    count(&o, s, 4, got);
    CHECK(got[0] > 0.08);

    /* min-p: those at least that share as likely as the most likely, which has 0.4 */
    o = PLAIN, o.min_p = 0.6; /* 0.24 and up */
    count(&o, s, 4, got);
    CHECK(got[0] == 0 && got[1] == 0 && fabs(got[2] - 3 / 7.0) < 0.01 && fabs(got[3] - 4 / 7.0) < 0.01);
    o.min_p = 0.3; /* 0.12 and up */
    count(&o, s, 4, got);
    CHECK(got[0] == 0 && fabs(got[1] - 2 / 9.0) < 0.01 && fabs(got[3] - 4 / 9.0) < 0.01);
    o.min_p = 1; /* the most likely alone */
    count(&o, s, 4, got);
    CHECK(got[3] > 0.999999);
    static const double TIED[3] = {0.4, 0.4, 0.2}; /* exactly as likely as the most likely is likely enough */
    float tied[3];
    as_scores(TIED, 3, tied);
    count(&o, tied, 3, got);
    CHECK(fabs(got[0] - 0.5) < 0.01 && fabs(got[1] - 0.5) < 0.01 && got[2] == 0);
    o = PLAIN, o.top_p = 0.5; /* two halves: the first reaches the share by itself */
    static const double HALVES[2] = {0.5, 0.5};
    as_scores(HALVES, 2, tied);
    count(&o, tied, 2, got);
    CHECK(got[0] > 0.999999 && got[1] == 0);

    /* The order. top-p and min-p look at the scores as the model gave them,
     * and the temperature only at what they left: evened out, the two that
     * stay come equally often, and the others never. */
    o = PLAIN, o.top_p = 0.65, o.temp = 100;
    count(&o, s, 4, got);
    CHECK(got[0] == 0 && got[1] == 0 && fabs(got[2] - 0.5) < 0.012 && fabs(got[3] - 0.5) < 0.012);
    o = PLAIN, o.min_p = 0.6, o.temp = 100;
    count(&o, s, 4, got);
    CHECK(got[0] == 0 && got[1] == 0 && fabs(got[2] - 0.5) < 0.012 && fabs(got[3] - 0.5) < 0.012);
    /* the share top-p adds up is each token's own, at every step: 0.4, 0.6, then 0.8 */
    static const double LOW[4] = {0.2, 0.2, 0.2, 0.4};
    float low[4];
    as_scores(LOW, 4, low);
    o = PLAIN, o.top_p = 0.7, o.temp = 100;
    count(&o, low, 4, got);
    CHECK(fabs(got[3] - 1 / 3.0) < 0.012 && fabs(got[0] - 1 / 3.0) < 0.012 && fabs(got[1] - 1 / 3.0) < 0.012 && got[2] == 0);
    /* top-k before top-p: of the two highest, 0.4 in 0.7 is under 0.6, so both stay; of all four, 0.4 and 0.3 would too */
    o = PLAIN, o.top_k = 2, o.top_p = 0.6;
    count(&o, s, 4, got);
    CHECK(got[1] == 0 && fabs(got[2] - 3 / 7.0) < 0.01);
    o.top_k = 3, o.top_p = 0.8; /* 4/9 and 3/9 are 0.78 of the three, so the third stays; of all four it would not be needed... */
    count(&o, s, 4, got);
    CHECK(got[0] == 0 && fabs(got[1] - 2 / 9.0) < 0.01);
}

static void test_unusable(void)
{
    char err[100];
    float s[5] = {1.0f, 2.0f, 3.0f, 2.5f, 0.0f};
    an_pick_opts o = PLAIN;
    o.top_k = 1;
    an_picker *p = an_picker_new(&o, 5, err, sizeof(err));
    CHECK(p != NULL);
    if (!p) return;
    CHECK(an_picker_next(p, s) == 2);
    CHECK(an_picker_next(p, NULL) == -1);
    s[2] = (float)strtod("nan", NULL); /* not a number: cannot come */
    CHECK(an_picker_next(p, s) == 3);
    s[3] = -INFINITY;
    CHECK(an_picker_next(p, s) == 1);
    s[0] = INFINITY; /* stands for the highest there is */
    CHECK(an_picker_next(p, s) == 0);
    s[0] = s[1] = s[4] = 2.0f; /* of equal ones the lowest token */
    CHECK(an_picker_next(p, s) == 0);
    for (int i = 0; i < 5; i++) s[i] = i % 2 ? -INFINITY : (float)strtod("nan", NULL);
    CHECK(an_picker_next(p, s) == -1); /* none can come */
    s[4] = -3.0e38f;
    CHECK(an_picker_next(p, s) == 4);
    an_picker_free(p);

    /* tokens that cannot come take no share, whatever the rules */
    static const double SHARE[6] = {0.1, 0, 0.3, 0, 0.6, 0};
    float t[6];
    double got[6];
    as_scores(SHARE, 6, t);
    count(&PLAIN, t, 6, got);
    CHECK(got[1] == 0 && got[3] == 0 && got[5] == 0 && fabs(got[0] - 0.1) < 0.01 && fabs(got[4] - 0.6) < 0.01);
    o = PLAIN, o.top_k = 5; /* more than can come */
    count(&o, t, 6, got);
    CHECK(got[1] == 0 && got[3] == 0 && got[5] == 0 && fabs(got[2] - 0.3) < 0.01);
}

static void test_repeat(void)
{
    char err[100];
    an_pick_opts o = PLAIN;
    o.top_k = 1, o.repeat = 1.1;

    /* above 0 a score is divided: 2 becomes 1.82, under 1.9 */
    float up[3] = {2.0f, 1.9f, 0.5f};
    o.last = 1; /* remembers one token */
    an_picker *p = an_picker_new(&o, 3, err, sizeof(err));
    int want1[6] = {0, 1, 0, 1, 0, 1};
    for (int i = 0; p && i < 6; i++) CHECK(an_picker_next(p, up) == want1[i]);
    an_picker_free(p);
    o.last = 2; /* remembers two: with both held against, the first leads; once it alone is remembered, the second is free again */
    p = an_picker_new(&o, 3, err, sizeof(err));
    int want2[9] = {0, 1, 0, 0, 1, 0, 0, 1, 0};
    for (int i = 0; p && i < 9; i++) CHECK(an_picker_next(p, up) == want2[i]);
    an_picker_free(p);
    o.last = 0; /* remembers nothing */
    p = an_picker_new(&o, 3, err, sizeof(err));
    for (int i = 0; p && i < 4; i++) CHECK(an_picker_next(p, up) == 0);
    an_picker_free(p);
    o.last = 1, o.repeat = 1.0; /* a rule of 1 is no rule */
    p = an_picker_new(&o, 3, err, sizeof(err));
    for (int i = 0; p && i < 4; i++) CHECK(an_picker_next(p, up) == 0);
    an_picker_free(p);

    /* at 0 and under it is multiplied, so that it falls there too: -1 becomes -1.1, under -1.05 */
    float down[3] = {-1.0f, -1.05f, -9.0f};
    o.repeat = 1.1;
    p = an_picker_new(&o, 3, err, sizeof(err));
    for (int i = 0; p && i < 6; i++) CHECK(an_picker_next(p, down) == want1[i]);
    an_picker_free(p);
    float zero[2] = {0.0f, -0.01f}; /* 0 stays 0 */
    p = an_picker_new(&o, 2, err, sizeof(err));
    for (int i = 0; p && i < 4; i++) CHECK(an_picker_next(p, zero) == 0);
    an_picker_free(p);

    /* a token that came twice among the last is held against once */
    float twice[2] = {2.0f, 1.7f}; /* 2 / 1.1 is 1.82: above 1.7; 2 / 1.21 would be 1.65 */
    o.last = 4;
    p = an_picker_new(&o, 2, err, sizeof(err));
    for (int i = 0; p && i < 6; i++) CHECK(an_picker_next(p, twice) == 0);
    an_picker_free(p);

    /* the rule comes before all the others: it is the lowered score that top-k looks at */
    o = PLAIN, o.top_k = 2, o.repeat = 100, o.last = 1024, o.temp = 0.01;
    float four[4] = {4.0f, 3.0f, 2.0f, 1.0f};
    p = an_picker_new(&o, 4, err, sizeof(err));
    int want3[4] = {0, 1, 2, 3}; /* each once it has come is far below the rest */
    for (int i = 0; p && i < 4; i++) CHECK(an_picker_next(p, four) == want3[i]);
    an_picker_free(p);

    /* it looks at the last `last` chosen and no further back: with three remembered of four, the fourth back is free again */
    o = PLAIN, o.top_k = 1, o.repeat = 100, o.last = 3;
    p = an_picker_new(&o, 4, err, sizeof(err));
    int want4[9] = {0, 1, 2, 3, 0, 1, 2, 3, 0};
    for (int i = 0; p && i < 9; i++) CHECK(an_picker_next(p, four) == want4[i]);
    an_picker_free(p);
}

static void test_seed(void)
{
    enum { N = 1000, LEN = 60 };
    static float flat[N];
    char err[100];
    int a[LEN], b[LEN], c[LEN], same_ab = 0, same_ac = 0, distinct = 0;
    an_pick_opts o = PLAIN;
    o.seed = 5;
    an_picker *p = an_picker_new(&o, N, err, sizeof(err)), *q = an_picker_new(&o, N, err, sizeof(err));
    o.seed = 6;
    an_picker *r = an_picker_new(&o, N, err, sizeof(err));
    CHECK(p && q && r);
    for (int i = 0; p && q && r && i < LEN; i++) {
        a[i] = an_picker_next(p, flat), b[i] = an_picker_next(q, flat), c[i] = an_picker_next(r, flat);
        same_ab += a[i] == b[i], same_ac += a[i] == c[i];
        int first = 1;
        for (int j = 0; j < i; j++) first = first && a[j] != a[i];
        distinct += first;
    }
    CHECK(same_ab == LEN); /* the same seed: the same tokens */
    CHECK(same_ac < 5);    /* another seed: others */
    CHECK(distinct > 50);  /* and not one token over and over */
    an_picker_free(p), an_picker_free(q), an_picker_free(r);

    /* a large vocabulary with a small top-k: the k highest wherever they stand */
    enum { BIG = 150000 };
    float *big = (float *)malloc(BIG * sizeof(float));
    double got = 0;
    CHECK(big != NULL);
    if (!big) return;
    for (int i = 0; i < BIG; i++) big[i] = (float)((i * 7919) % 1000) / 100.0f; /* 0 to 9.99, the highest many times over */
    big[149999] = 12.0f, big[77] = 11.5f, big[70000] = 11.0f;
    o = PLAIN, o.top_k = 3, o.temp = 100;
    p = an_picker_new(&o, BIG, err, sizeof(err));
    CHECK(p != NULL);
    for (int i = 0; p && i < 3000; i++) {
        int t = an_picker_next(p, big);
        CHECK(t == 149999 || t == 77 || t == 70000);
        got += t == 77;
    }
    CHECK(got > 800 && got < 1200);
    an_picker_free(p);
    o.top_k = 40, o.temp = 0.01; /* forty in, and the highest of them comes */
    p = an_picker_new(&o, BIG, err, sizeof(err));
    CHECK(p && an_picker_next(p, big) == 149999);
    an_picker_free(p);
    free(big);
}

int main(void)
{
    test_settings();
    test_shares();
    test_unusable();
    test_repeat();
    test_seed();
    return t_report("pick");
}
