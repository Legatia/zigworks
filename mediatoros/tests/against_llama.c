/* against_llama LIBRARY MODEL [OTHER [STEPS ADAPTER]]: the training engine
 * held against llama.cpp itself on the same model file. Not one of the tests
 * that run by themselves, as it needs a llama.cpp: scripts/against-llama.sh
 * builds and runs it, and says what it shows.
 *
 * Both are given the same made-up tokens, so the model needs no words: the
 * small models that make_model writes will do, and so will a real one. For
 * every place it compares the score each gives to every token there is.
 * With OTHER, llama.cpp loads that file in the model's place (the same model
 * with its numbers stored another way; "-" for none). With STEPS, the engine
 * first trains that many steps on those tokens and saves the adapter, which
 * llama.cpp then loads: so the way back and the adapter file are held
 * against it too.
 *
 * It includes the backend's source to get at the library the way the backend
 * does, so it is built without src/backend_llama.c. */
#include "../src/backend_llama.c"
#include "mediatoros/train.h"

static double surprise(const float *z, int n, int want)
{
    double top = z[0], sum = 0;
    for (int i = 1; i < n; i++)
        if (z[i] > top) top = z[i];
    for (int i = 0; i < n; i++) sum += exp(z[i] - top);
    return log(sum) + top - z[want];
}

int main(int argc, char **argv)
{
    enum { MOST = 256 };
    static int32_t tok[MOST];
    static int8_t all[MOST];
    char err[1500] = "";
    if (argc < 3) return fprintf(stderr, "usage: against_llama LIBRARY MODEL [OTHER|- [STEPS ADAPTER]]\n"), 2;
    const char *other = argc > 3 && strcmp(argv[3], "-") != 0 ? argv[3] : argv[2];
    int steps = argc > 5 ? atoi(argv[4]) : 0, n = getenv("AGAINST_PIECE") ? atoi(getenv("AGAINST_PIECE")) : 48;
    if (n < 2 || n > MOST) n = 48;
    memset(all, 1, sizeof(all));

    an_trainer tr;
    an_train_opts to = {argv[2], steps ? argv[5] : NULL, n, 4, 8, 0, 1};
    an_train *t = an_train_open(&to, &tr, err, sizeof(err));
    if (!t) return printf("the engine: %s\n", err), 1;
    int vocab = an_train_vocab(t);
    uint32_t seed = 12345;
    for (int i = 0; i < n; i++) {
        seed = seed * 1664525u + 1013904223u;
        tok[i] = (int32_t)((seed >> 9) % (uint32_t)vocab);
    }
    for (int s = 0; s < steps; s++) {
        double loss;
        if (tr.step(t, tok, NULL, 0.01, &loss) != 0) return printf("step %d: %s\n", s + 1, tr.why(t)), 1;
        if (s == 0 || s == steps - 1) printf("  step %d: loss %.4f\n", s + 1, loss);
    }
    if (steps && tr.save(t) != 0) return printf("saving: %s\n", tr.why(t)), 1;

    an_llama_opts o;
    memset(&o, 0, sizeof(o));
    o.library = argv[1], o.gguf = other, o.ctx = n, o.threads = 4;
    if (steps) o.adapter = argv[5];
    an_llama_model *m = an_llama_open(&o, err, sizeof(err));
    if (!m) return printf("llama.cpp: %s\n", err), 1;
    if (m->n_vocab != vocab) return printf("llama.cpp finds %d tokens, the engine %d\n", m->n_vocab, vocab), 1;

    float *ours = (float *)malloc((size_t)n * (size_t)vocab * sizeof(float));
    if (!ours || an_train_scores(t, tok, n, 0, n, ours) != 0) return printf("the engine gave no scores\n"), 1;
    llama_session *s = (llama_session *)llama_session_new(m);
    if (!s) return printf("llama.cpp starts no session\n"), 1;
    llama_batch b;
    memset(&b, 0, sizeof(b));
    b.n_tokens = n, b.token = tok, b.logits = all;
    if (m->api.decode(s->ctx, b) != 0) return printf("llama.cpp could not run the tokens\n"), 1;
    double worst = 0, sum_abs = 0, l_ours = 0, l_theirs = 0, span = 0;
    int same_top = 0, close_top = 0;
    for (int i = 0; i < n; i++) {
        const float *z = m->api.get_logits_ith(s->ctx, i), *y = ours + (size_t)i * vocab;
        int a = 0, c = 0;
        double lo = z[0];
        for (int v = 0; v < vocab; v++) {
            double d = fabs(z[v] - y[v]);
            worst = d > worst ? d : worst;
            sum_abs += d;
            if (z[v] > z[a]) a = v;
            if (y[v] > y[c]) c = v;
            if (z[v] < lo) lo = z[v];
        }
        span += z[a] - lo;
        same_top += a == c;
        close_top += a != c && fabs(z[a] - z[c]) < 2 * worst + 1e-6; /* a tie, but for rounding */
        if (i + 1 < n) l_theirs += surprise(z, vocab, tok[i + 1]), l_ours += surprise(y, vocab, tok[i + 1]);
    }
    printf("%d places, %d tokens: loss llama.cpp %.5f, the engine %.5f; a score differs by %.6f as a rule and %.5f at most, where scores span %.1f; "
           "the same most likely token at %d places",
           n, vocab, l_theirs / (n - 1), l_ours / (n - 1), sum_abs / n / vocab, worst, span / n, same_top);
    if (close_top) printf(" (and a tie at %d more)", close_top);
    printf("\n");
    /* Alike: as near as two programs get that add up the same 32-bit numbers in another order. Seen here: a
     * score off by a 20,000th of what scores span as a rule, on the small models and on a real one alike, and
     * by a 600th at most; the loss off by 0.0008 at most, on a real model with made-up tokens. A mistake in how
     * a model is built moved all of them by far more, each time one was planted. */
    double as_a_rule = sum_abs / n / vocab, spans = span / n;
    int alike = fabs(l_theirs - l_ours) / (n - 1) < 2e-3 && as_a_rule < spans / 5000 && worst < spans / 200 && same_top + close_top == n;
    free(ours);
    llama_session_free(s);
    an_llama_close(m);
    an_train_close(t);
    return alike ? 0 : 3;
}
