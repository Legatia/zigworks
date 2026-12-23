#include "mediatoros/backend.h"
#include "../src/kernel.h"
#include "t.h"

#include <stdlib.h>

static double max_abs_diff(const float *a, const float *b, int n)
{
    double m = 0.0;
    for (int i = 0; i < n; i++) {
        double d = fabs((double)a[i] - (double)b[i]);
        if (d > m) m = d;
    }
    return m;
}

int main(void)
{
    char err[200];

    /* the kernel against a matrix product written the obvious way */
    {
        enum { N = 3, IN = 5, OUT = 4 };
        float X[N * IN], Wt[IN * OUT], b[OUT], Y[N * OUT];
        for (int i = 0; i < N * IN; i++) X[i] = (float)(i % 7) - 3.0f;
        for (int i = 0; i < IN * OUT; i++) Wt[i] = (float)(i % 5) * 0.5f - 1.0f;
        for (int i = 0; i < OUT; i++) b[i] = (float)i;
        an_linear_f32(Y, X, Wt, b, N, IN, OUT);
        for (int i = 0; i < N; i++)
            for (int j = 0; j < OUT; j++) {
                float want = b[j];
                for (int k = 0; k < IN; k++) want += X[i * IN + k] * Wt[k * OUT + j];
                CHECK(fabsf(Y[i * OUT + j] - want) < 1e-4f);
            }
    }

    an_ref_cfg cfg = {97, 48, 3, 4, 200}; /* vocab, width, layers, heads, context */
    an_ref_model *m = an_ref_model_create(&cfg, 123, err, sizeof(err));
    CHECK(m != NULL);
    if (!m) return t_report("backend");

    an_model desc;
    an_ref_model_describe(m, &desc);
    CHECK_NEAR(desc.params, 3.0 * 12.0 * 48.0 * 48.0 + 48.0 * 97.0, 1e-12);
    CHECK(desc.bits == 32 && desc.n_layers == 3 && desc.d_model == 48);
    CHECK(an_model_validate(&desc, err, sizeof(err)) == 0);

    enum { NTOK = 150 };
    int32_t toks[NTOK];
    for (int i = 0; i < NTOK; i++) toks[i] = (int32_t)((i * 31 + 7) % cfg.vocab);

    an_ref_session *a = an_ref_session_create(m), *b = an_ref_session_create(m), *c = an_ref_session_create(m);
    CHECK(a && b && c);
    CHECK(an_ref_logits(a) == NULL && an_ref_argmax(a) == -1); /* nothing evaluated yet */

    /* The same tokens fed three ways must give the same logits:
     * a) all at once (internally split into 64-token chunks),
     * b) one token at a time through the KV cache,
     * c) in uneven pieces. This is the property preemption relies on. */
    CHECK(an_ref_eval(a, toks, NTOK) == 0);
    for (int i = 0; i < NTOK; i++) CHECK(an_ref_eval(b, &toks[i], 1) == 0);
    CHECK(an_ref_eval(c, toks, 1) == 0);
    CHECK(an_ref_eval(c, toks + 1, 70) == 0);
    CHECK(an_ref_eval(c, toks + 71, 64) == 0);
    CHECK(an_ref_eval(c, toks + 135, 15) == 0);
    CHECK(an_ref_position(a) == NTOK && an_ref_position(b) == NTOK && an_ref_position(c) == NTOK);
    const float *la = an_ref_logits(a), *lb = an_ref_logits(b), *lc = an_ref_logits(c);
    CHECK(la && lb && lc);
    if (la && lb && lc) {
        int finite = 1;
        double spread = 0.0;
        for (int v = 0; v < cfg.vocab; v++) {
            if (!isfinite(la[v])) finite = 0;
            if (fabs((double)la[v] - (double)la[0]) > spread) spread = fabs((double)la[v] - (double)la[0]);
        }
        CHECK(finite);
        CHECK(spread > 0.1); /* the output actually depends on the weights */
        /* same arithmetic in the same order: any real difference is a bug */
        CHECK(max_abs_diff(la, lb, cfg.vocab) < 1e-5);
        CHECK(max_abs_diff(la, lc, cfg.vocab) < 1e-5);
        CHECK(an_ref_argmax(a) == an_ref_argmax(b) && an_ref_argmax(a) == an_ref_argmax(c));
    }

    /* the logits depend on the context, not just the last token */
    an_ref_session_reset(c);
    CHECK(an_ref_position(c) == 0 && an_ref_logits(c) == NULL);
    CHECK(an_ref_eval(c, &toks[NTOK - 1], 1) == 0);
    CHECK(max_abs_diff(la, an_ref_logits(c), cfg.vocab) > 0.1);
    /* ... and on the order of the context: swap two early tokens */
    {
        int32_t swapped[NTOK];
        memcpy(swapped, toks, sizeof(swapped));
        swapped[3] = toks[90];
        swapped[90] = toks[3];
        an_ref_session_reset(c);
        CHECK(an_ref_eval(c, swapped, NTOK) == 0);
        CHECK(max_abs_diff(la, an_ref_logits(c), cfg.vocab) > 0.01);
    }
    /* causality: tokens fed later must not change what was computed before.
     * Evaluate a prefix, note the logits, then compare with the same prefix
     * evaluated as part of a longer chunk followed by a rewind. */
    {
        float keep[97];
        an_ref_session_reset(c);
        CHECK(an_ref_eval(c, toks, 40) == 0);
        memcpy(keep, an_ref_logits(c), sizeof(keep));
        /* the next-token logits after 40 tokens, reached one token at a time */
        an_ref_session_reset(b);
        for (int i = 0; i < 40; i++) CHECK(an_ref_eval(b, &toks[i], 1) == 0);
        CHECK(max_abs_diff(keep, an_ref_logits(b), cfg.vocab) < 1e-5);
        /* feed 24 more in the same call as the last 8 of the prefix, then
         * continue: the result must match a run that never batched them */
        an_ref_session_reset(c);
        CHECK(an_ref_eval(c, toks, 32) == 0);
        CHECK(an_ref_eval(c, toks + 32, 32) == 0); /* positions 32..63 in one chunk */
        an_ref_session_reset(b);
        for (int i = 0; i < 64; i++) CHECK(an_ref_eval(b, &toks[i], 1) == 0);
        CHECK(max_abs_diff(an_ref_logits(c), an_ref_logits(b), cfg.vocab) < 1e-5);
        an_ref_session_reset(b);
        for (int i = 0; i < NTOK; i++) CHECK(an_ref_eval(b, &toks[i], 1) == 0); /* restore b for the checks below */
    }

    /* bad input changes nothing */
    int32_t bad_tok = cfg.vocab, neg = -1;
    CHECK(an_ref_eval(a, &bad_tok, 1) != 0 && an_ref_eval(a, &neg, 1) != 0);
    CHECK(an_ref_eval(a, toks, 0) != 0);
    CHECK(an_ref_eval(a, toks, cfg.ctx - NTOK + 1) != 0); /* would overflow the context */
    CHECK(an_ref_position(a) == NTOK);
    CHECK(an_ref_eval(a, toks, cfg.ctx - NTOK) == 0);     /* exactly fills it */
    CHECK(an_ref_position(a) == cfg.ctx);
    CHECK(an_ref_eval(a, toks, 1) != 0);

    /* same seed, same model; different seed, different model */
    an_ref_model *m2 = an_ref_model_create(&cfg, 123, err, sizeof(err));
    an_ref_model *m3 = an_ref_model_create(&cfg, 124, err, sizeof(err));
    CHECK(m2 && m3);
    an_ref_session *s2 = an_ref_session_create(m2), *s3 = an_ref_session_create(m3);
    CHECK(s2 && s3);
    CHECK(an_ref_eval(s2, toks, 20) == 0 && an_ref_eval(s3, toks, 20) == 0);
    an_ref_session_reset(b);
    CHECK(an_ref_eval(b, toks, 20) == 0);
    CHECK(max_abs_diff(an_ref_logits(b), an_ref_logits(s2), cfg.vocab) == 0.0);
    CHECK(max_abs_diff(an_ref_logits(b), an_ref_logits(s3), cfg.vocab) > 0.1);

    /* end to end through the generic backend interface */
    int32_t out1[12], out2[12];
    an_gen_timing tm;
    CHECK(an_generate(&AN_BACKEND_REF, m, toks, 40, 12, 16, out1, &tm) == 0);
    CHECK(an_generate(&AN_BACKEND_REF, m, toks, 40, 12, 64, out2, NULL) == 0);
    CHECK(memcmp(out1, out2, sizeof(out1)) == 0); /* chunk size does not change the answer */
    for (int i = 0; i < 12; i++) CHECK(out1[i] >= 0 && out1[i] < cfg.vocab);
    CHECK(tm.prefill_s > 0.0 && tm.decode_s > 0.0);
    /* greedy decoding by hand gives the same tokens */
    an_ref_session_reset(b);
    CHECK(an_ref_eval(b, toks, 40) == 0);
    for (int i = 0; i < 12; i++) {
        int32_t t = (int32_t)an_ref_argmax(b);
        CHECK(t == out1[i]);
        if (i < 11) CHECK(an_ref_eval(b, &t, 1) == 0);
    }
    int32_t longp[190];
    for (int i = 0; i < 190; i++) longp[i] = (int32_t)(i % cfg.vocab);
    CHECK(an_generate(&AN_BACKEND_REF, m, longp, 190, 12, 64, out1, NULL) != 0); /* 190 + 11 > context */

    /* configurations that make no sense are refused */
    an_ref_cfg bad = cfg;
    bad.n_heads = 5; /* 48 is not divisible by 5 */
    CHECK(an_ref_model_create(&bad, 1, err, sizeof(err)) == NULL);
    bad = cfg;
    bad.vocab = 1;
    CHECK(an_ref_model_create(&bad, 1, err, sizeof(err)) == NULL);
    CHECK(an_ref_model_create(NULL, 1, err, sizeof(err)) == NULL);

    an_ref_session_free(a);
    an_ref_session_free(b);
    an_ref_session_free(c);
    an_ref_session_free(s2);
    an_ref_session_free(s3);
    an_ref_model_free(m);
    an_ref_model_free(m2);
    an_ref_model_free(m3);
    return t_report("backend");
}
