/* The llama.cpp backend, run against stand-in libraries (fake_llama.c).
 * Usage: test_llama LIBRARY OLDER_LIBRARY LIBRARY_WITH_A_FUNCTION_MISSING LIBRARY_THAT_TRAINS */
#include "../src/files.h"
#include "mediatoros/backend.h"
#include "mediatoros/tools.h"
#include "../src/threads.h"
#include "t.h"

#include <math.h>
#include <stdlib.h>
#if !defined(_WIN32)
#include <sys/stat.h>
#include <unistd.h>
#endif

static an_llama_model *open_model(const char *lib, const char *gguf, const char *device, int ctx, char *err, size_t errlen)
{
    an_llama_opts o;
    memset(&o, 0, sizeof(o));
    o.library = lib;
    o.gguf = gguf;
    o.device = device;
    o.ctx = ctx;
    o.threads = 2;
    err[0] = '\0';
    return an_llama_open(&o, err, errlen);
}

static an_jdoc *parse(const char *json) { return an_json_parse(json, strlen(json), NULL, 0); }

/* Two threads open models at the same time; each hears about its own. */
typedef struct {
    const char *lib, *gguf, *why;
    int wrong;
    an_thread t;
} opener;

static void open_often(void *arg)
{
    opener *o = (opener *)arg;
    for (int i = 0; i < 200; i++) {
        char err[1200] = "";
        an_llama_opts opts;
        memset(&opts, 0, sizeof(opts));
        opts.library = o->lib;
        opts.gguf = o->gguf;
        an_llama_model *m = an_llama_open(&opts, err, sizeof(err));
        if (o->why ? m || !strstr(err, o->why) : !m) o->wrong++;
        an_llama_close(m);
    }
}

static int refused(const char *lib, const char *gguf, const char *device, const char *why)
{
    char err[600];
    an_llama_model *m = open_model(lib, gguf, device, 0, err, sizeof(err));
    int ok = !m && strstr(err, why) != NULL;
    if (!ok) fprintf(stderr, "wanted \"%s\", got \"%s\"\n", why, m ? "a model" : err);
    an_llama_close(m);
    return ok;
}

/* ---------- fine-tuning ------------------------------------------------- */

/* What the toy's loss should be on a text that only says "a", worked out from
 * how fake_llama.c scores: -1 - i for token i, 5 for the one after the last,
 * and the adapter's number on top for the last one itself. */
static double loss_on_a(double strength)
{
    double total = 0;
    for (int i = 0; i < 257; i++) total += exp(i == 'b' ? 5.0 : i == 'a' ? -1.0 - 'a' + strength : -1.0 - i);
    return log(total) - (-1.0 - 'a' + strength);
}

static int close_to(double a, double b) { return fabs(a - b) < 1e-3; }

static int g_pairs; /* whether the tuner is for pairs */
static an_llama_tuner *open_tuner(const char *lib, const char *gguf, const char *device, int ctx, int rank, int blocks,
                                  const char *out, an_trainer *t, char *err, size_t errlen)
{
    an_llama_opts o;
    an_llama_tune_opts to = {rank, g_pairs, blocks, 7, out};
    memset(&o, 0, sizeof(o));
    o.library = lib;
    o.gguf = gguf;
    o.device = device;
    o.ctx = ctx;
    o.threads = 2;
    err[0] = '\0';
    return an_llama_tune_open(&o, &to, t, err, errlen);
}

static int tuner_refused(const char *lib, const char *gguf, const char *device, int ctx, int rank, const char *why)
{
    char err[600];
    an_trainer b;
    an_llama_tuner *t = open_tuner(lib, gguf, device, ctx, rank, 0, "x.gguf", &b, err, sizeof(err));
    int ok = !t && strstr(err, why) != NULL;
    if (!ok) fprintf(stderr, "wanted \"%s\", got \"%s\"\n", why, t ? "a tuner" : err);
    an_llama_tune_close(t);
    return ok;
}

static void make_folder(const char *path)
{
#if defined(_WIN32)
    wchar_t w[300];
    CHECK(MultiByteToWideChar(CP_UTF8, 0, path, -1, w, 300) && CreateDirectoryW(w, NULL));
#else
    CHECK(mkdir(path, 0700) == 0);
#endif
}

static int remove_folder(const char *path)
{
#if defined(_WIN32)
    wchar_t w[300];
    return MultiByteToWideChar(CP_UTF8, 0, path, -1, w, 300) && RemoveDirectoryW(w) ? 0 : -1;
#else
    return rmdir(path);
#endif
}

static long file_size(const char *path)
{
    FILE *f = an_fopen(path, "rb");
    if (!f) return -1;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fclose(f);
    return n;
}

/* What the toy's loss should be if token b is to come after token a. */
static double loss_after(int a, int b, double strength)
{
    double total = 0, mine = 0;
    int next = a == 'z' || a == 256 ? 256 : a + 1;
    for (int i = 0; i < 257; i++) {
        double s = (i == next ? 5.0 : -1.0 - i) + (i == a ? strength : 0);
        total += exp(s);
        if (i == b) mine = s;
    }
    return log(total) - mine;
}

/* Which tokens of a text with masks are learned, and that the check counts the same ones. */
static void test_masks(const char *lib, const char *gguf)
{
    char err[600];
    an_trainer tr;
    int32_t text[257];
    int8_t learn[257];
    double loss = 0;
    /* 5 to 8 are an answer of four times "a" after a ":", then the end mark; the rest never repeats itself */
    for (int i = 0; i < 257; i++) text[i] = 'b' + i % 2, learn[i] = 0;
    text[4] = ':';
    for (int i = 5; i < 9; i++) text[i] = 'a';
    text[9] = 256;
    for (int i = 5; i < 10; i++) learn[i] = 1;
    an_llama_tuner *t = open_tuner(lib, gguf, NULL, 0, 8, 0, "x.gguf", &tr, err, sizeof(err));
    CHECK(t != NULL);
    if (!t) return;
    CHECK(tr.step(t, text, NULL, 0.05, &loss) == 0 && tr.step(t, text, learn, 0.05, &loss) == -1); /* this one was not made for masks */
    an_llama_tune_close(t);
    g_pairs = 1;
    t = open_tuner(lib, gguf, NULL, 0, 8, 0, "x.gguf", &tr, err, sizeof(err));
    if (!t) fprintf(stderr, "%s\n", err);
    CHECK(t != NULL);
    g_pairs = 0;
    if (!t) return;
    double want = (loss_after(':', 'a', 0) + 3 * loss_after('a', 'a', 0) + loss_after('a', 256, 0)) / 5;
    CHECK(tr.loss(t, text, learn, 20, &loss) == 0 && close_to(loss, want));
    CHECK(tr.step(t, text, learn, 0.05, &loss) == 0 && loss == 3.0); /* 3 of 5 repeat the one before: 50 * 0.6 */
    CHECK(tr.step(t, text, NULL, 0.05, &loss) == -1); /* not with the masks from last time */
    want = (loss_after(':', 'a', 30) + 3 * loss_after('a', 'a', 30) + loss_after('a', 256, 30)) / 5;
    CHECK(tr.loss(t, text, learn, 20, &loss) == 0 && close_to(loss, want));
    /* the last one of a step can be learned too, and nothing at all is a mistake */
    memset(learn, 0, sizeof(learn));
    CHECK(tr.loss(t, text, learn, 20, &loss) == -1);
    CHECK(tr.step(t, text, learn, 0.05, &loss) == -1);
    learn[256] = 1;
    text[255] = text[256] = 'c';
    text[254] = 'b';
    CHECK(tr.step(t, text, learn, 0.05, &loss) == 0);
    learn[256] = 0;
    learn[6] = 1;
    CHECK(tr.loss(t, text, learn, 20, &loss) == 0 && close_to(loss, loss_after('a', 'a', 80)));
    an_llama_tune_close(t);
}

static void put_file(const char *path, const char *text)
{
    FILE *f = an_fopen(path, "wb");
    CHECK(f != NULL);
    if (!f) return;
    fputs(text, f);
    fclose(f);
}

/* A conversation as text: the start mark is ^ and the end mark is $. */
static const char *shown(const int32_t *tok, int n)
{
    static char s[2000];
    int at = 0;
    for (int i = 0; i < n && at < 1990; i++) s[at++] = tok[i] == 1 ? '^' : tok[i] == 256 ? '$' : (char)tok[i];
    s[at] = 0;
    return s;
}

static int chat_refused(const char *lib, const char *kind, const an_turn *turns, int n, const char *why)
{
    char err[600] = "";
    int32_t tok[500];
    int8_t learn[500];
    put_file("test_llama_kind.gguf", kind);
    an_llama_model *m = open_model(lib, "test_llama_kind.gguf", NULL, 600, err, sizeof(err));
    int got = m ? an_llama_chat(m, turns, n, tok, learn, 500, err, sizeof(err)) : 0, ok = got == -1 && strstr(err, why);
    if (!ok) fprintf(stderr, "wanted \"%s\", got %d \"%s\"\n", why, got, err);
    an_llama_close(m);
    remove("test_llama_kind.gguf");
    return ok;
}

static void test_chat(const char *lib, const char *gguf)
{
    char err[600] = "";
    int32_t tok[500];
    int8_t learn[500];
    an_turn t[5] = {{"system", "S"}, {"user", "a<end>"}, {"assistant", "bc"}, {"user", "d"}, {"assistant", "<end>e"}};
    an_llama_model *m = open_model(lib, gguf, NULL, 600, err, sizeof(err));
    CHECK(m != NULL);
    if (!m) return;
    /* a question: what is in it stays plain letters, and the answer is begun */
    int n = an_llama_chat(m, t + 1, 1, tok, NULL, 500, err, sizeof(err));
    CHECK(n > 0 && strcmp(shown(tok, n), "^<user>a<end>$\n<assistant>") == 0);
    n = an_llama_chat(m, t, 2, tok, learn, 500, err, sizeof(err));
    CHECK(n > 0 && strcmp(shown(tok, n), "^<system>S$\n<user>a<end>$\n<assistant>") == 0);
    for (int i = 0; i < n; i++) CHECK(learn[i] == 0);
    /* with answers: they and their end mark are learned, nothing else */
    memset(learn, 5, sizeof(learn));
    n = an_llama_chat(m, t, 5, tok, learn, 500, err, sizeof(err));
    static const char *const ALL = "^<system>S$\n<user>a<end>$\n<assistant>bc$\n<user>d$\n<assistant><end>e$\n";
    CHECK(n == (int)strlen(ALL) && strcmp(shown(tok, n), ALL) == 0);
    const char *first = strstr(ALL, "bc$"), *second = strstr(ALL, "<end>e$");
    for (int i = 0; i < n; i++)
        CHECK(learn[i] == ((i >= first - ALL && i < first - ALL + 3) || (i >= second - ALL && i < second - ALL + 7)));
    /* a mark in a text is not mistaken for the place of one */
    an_turn odd[2] = {{"user", "{mediatoros#1}{mediatoros#0}"}, {"assistant", "{mediatoros#0}"}};
    n = an_llama_chat(m, odd, 2, tok, learn, 500, err, sizeof(err));
    CHECK(n > 0 && strcmp(shown(tok, n), "^<user>{mediatoros#1}{mediatoros#0}$\n<assistant>{mediatoros#0}$\n") == 0);
    /* exactly as much room as it takes, and less */
    n = an_llama_chat(m, t, 5, tok, learn, 500, err, sizeof(err));
    CHECK(an_llama_chat(m, t, 5, tok, learn, n, err, sizeof(err)) == n);
    for (int room = 1; room < n; room++) CHECK(an_llama_chat(m, t, 5, tok, learn, room, err, sizeof(err)) == -1 && strstr(err, "does not fit"));
    CHECK(an_llama_chat(m, t, 0, tok, learn, 500, err, sizeof(err)) == -1);
    static an_turn lots[65];
    for (int i = 0; i < 65; i++) lots[i] = t[1 + i % 2];
    CHECK(an_llama_chat(m, lots, 65, tok, learn, 500, err, sizeof(err)) == -1 && strstr(err, "1 to 64"));
    static int32_t roomy[4000];
    CHECK(an_llama_chat(m, lots, 64, roomy, NULL, 4000, err, sizeof(err)) > 64);
    an_llama_close(m);

    CHECK(chat_refused(lib, "GGUFn...", t, 2, "no chat format"));
    CHECK(chat_refused(lib, "GGUFu...", t, 2, "no chat format"));
    CHECK(chat_refused(lib, "GGUFs...", t, 2, "no chat format")); /* it would leave the system's part out */
    CHECK(chat_refused(lib, "GGUFr...", t, 2, "no chat format"));
    CHECK(chat_refused(lib, "GGUFe...", t, 3, "no mark for the end"));
    CHECK(chat_refused(lib, "GGUFd...", t, 3, "cannot be trained yet"));
}

static void test_tuning(const char *plain, const char *older, const char *lib, const char *gguf, const char *junk)
{
    const char *out = "test_ad\xC3\xA9.gguf", *part = "test_ad\xC3\xA9.gguf.part";
    const an_backend *b = &AN_BACKEND_LLAMA;
    char err[600];
    an_trainer tr;
    static int32_t text[1025];
    double loss = 0;

    /* not with a library that cannot, not on a GPU, not with settings that make no sense */
    CHECK(tuner_refused(plain, gguf, NULL, 0, 8, "llama_lora_training_init"));
    CHECK(tuner_refused(plain, gguf, NULL, 0, 8, "QVAC Fabric"));
    CHECK(tuner_refused(older, gguf, NULL, 0, 8, "settings in a way"));
    CHECK(tuner_refused(lib, gguf, "FakeGPU0", 0, 8, "only runs on the CPU"));
    CHECK(tuner_refused(lib, gguf, NULL, 100, 8, "multiple of 256"));
    CHECK(tuner_refused(lib, gguf, NULL, 0, 0, "rank from 1"));
    CHECK(tuner_refused(lib, gguf, NULL, 0, 257, "rank from 1"));
    CHECK(tuner_refused(lib, gguf, NULL, 5120, 8, "that long")); /* the model takes 5000 */
    CHECK(tuner_refused(lib, junk, NULL, 0, 8, "not a GGUF file"));
    CHECK(tuner_refused(lib, gguf, NULL, 0, 13, "cannot make an adapter for this model: fake: unlucky"));
    CHECK(tuner_refused("no/such/library", gguf, NULL, 0, 8, "cannot open the library"));

    /* one step at a time */
    an_remove(out);
    an_llama_tuner *t = open_tuner(lib, gguf, "cpu", 0, 8, 0, out, &tr, err, sizeof(err));
    if (!t) fprintf(stderr, "%s\n", err);
    CHECK(t && tr.piece == 256 && b->vocab(an_llama_tune_model(t)) == 257);
    if (!t) return;
    for (int i = 0; i < 1025; i++) text[i] = 'a';
    CHECK(tr.loss(t, text, NULL, 256, &loss) == 0 && close_to(loss, loss_on_a(0)));
    CHECK(tr.loss(t, text, NULL, 2, &loss) == 0 && close_to(loss, loss_on_a(0)));
    int32_t ab[2] = {'a', 'b'}; /* the same scores, but the token that comes next has 5 instead of -1 - 'a' */
    CHECK(tr.loss(t, ab, NULL, 2, &loss) == 0 && close_to(loss, loss_on_a(0) - 1.0 - 'a' - 5.0));
    CHECK(tr.step(t, text, NULL, 0.05, &loss) == 0 && loss == 3.0);
    CHECK(tr.step(t, text, NULL, 0.055, &loss) == 0 && loss == 3.0); /* each at its own rate, and one result at a time */
    CHECK(tr.loss(t, text, NULL, 256, &loss) == 0 && close_to(loss, loss_on_a(105)) && loss < 0.2);
    CHECK(tr.save(t) == 0 && file_size(out) == 12 && file_size(part) == -1);
    CHECK(tr.step(t, text, NULL, 0.05, &loss) == 0 && tr.save(t) == 0 && file_size(out) == 12); /* in the place of the first */
    /* if it cannot be written, what was kept before is still there */
    make_folder(part);
    CHECK(tr.step(t, text, NULL, 0.05, &loss) == 0 && tr.save(t) == -1 && tr.save(t) == -1 && file_size(out) == 12);
    CHECK(remove_folder(part) == 0);
    /* the labels are what comes next: this never repeats itself, so the toy learns nothing */
    int32_t next[257];
    for (int i = 0; i < 257; i++) next[i] = 'b' + i % 2;
    CHECK(tr.step(t, next, NULL, 0.05, &loss) == 0);
    CHECK(tr.loss(t, text, NULL, 256, &loss) == 0 && close_to(loss, loss_on_a(205)));
    /* what would make the library stop the program does not get there */
    next[256] = 257;
    CHECK(tr.step(t, next, NULL, 0.05, &loss) == -1);
    next[256] = 'b';
    next[3] = -1;
    CHECK(tr.step(t, next, NULL, 0.05, &loss) == -1 && tr.loss(t, next, NULL, 256, &loss) == -1);
    CHECK(tr.loss(t, text, NULL, 1, &loss) == -1 && tr.loss(t, text, NULL, 257, &loss) == -1);
    CHECK(tr.step(t, text, NULL, 0, &loss) == -1);
    /* an error that is only logged */
    next[3] = 'c';
    next[0] = 'X';
    CHECK(tr.step(t, next, NULL, 0.05, &loss) == -1 && strstr(tr.why(t), "fake: device lost"));
    CHECK(tr.step(t, text, NULL, 0.05, &loss) == 0); /* and is over then */
    an_llama_tune_close(t);

    /* only the last blocks: a quarter of the toy, so a quarter of the effect */
    t = open_tuner(lib, gguf, NULL, 768, 4, 3, out, &tr, err, sizeof(err));
    CHECK(t && tr.piece == 768);
    CHECK(t && tr.step(t, text, NULL, 0.4, &loss) == 0 && tr.loss(t, text, NULL, 768, &loss) == 0 && close_to(loss, loss_on_a(100)));
    an_llama_tune_close(t);
    t = open_tuner(lib, gguf, NULL, 0, 4, 99, "no-such-folder/a.gguf", &tr, err, sizeof(err)); /* more than there are = all */
    CHECK(t && tr.step(t, text, NULL, 0.1, &loss) == 0 && tr.loss(t, text, NULL, 256, &loss) == 0 && close_to(loss, loss_on_a(100)));
    CHECK(t && tr.save(t) == -1);
    an_llama_tune_close(t);
    /* a library that fails half way through the file: nothing of it is left to hold the space or to be in
     * the next run's way */
    t = open_tuner(lib, gguf, NULL, 0, 4, 0, "test_halfway.gguf", &tr, err, sizeof(err));
    CHECK(t && tr.step(t, text, NULL, 0.05, &loss) == 0 && tr.save(t) == -1);
    CHECK(file_size("test_halfway.gguf") == -1 && file_size("test_halfway.gguf.part") == -1);
    an_llama_tune_close(t);

    /* all of it, and then the adapter with the ordinary library */
    an_tune_opts how;
    an_tune_result r;
    memset(&how, 0, sizeof(how));
    how.rounds = 2;
    an_tune_data d;
    memset(&d, 0, sizeof(d));
    d.tokens = text;
    d.n = 1025;
    how.rate = 0.034; /* six steps, which come to 111 in all */
    t = open_tuner(lib, gguf, NULL, 0, 8, 0, out, &tr, err, sizeof(err));
    CHECK(t && an_tune(&tr, t, &d, &how, &r, err, sizeof(err)) == 0);
    CHECK(close_to(r.check_before, loss_on_a(0)) && close_to(r.check_after, loss_on_a(110.5)) && r.best_round == 2);
    an_llama_tune_close(t);
    for (int with = 0; with < 2; with++) {
        an_llama_opts o;
        memset(&o, 0, sizeof(o));
        o.library = plain;
        o.gguf = gguf;
        o.threads = 1;
        o.adapter = with ? out : NULL;
        an_llama_model *m = an_llama_open(&o, err, sizeof(err));
        int32_t in[1] = {'a'}, made[2] = {0, 0};
        an_gen_timing tm;
        CHECK(m && an_generate(b, m, in, 1, 2, 0, made, &tm) == 0);
        CHECK(with ? made[0] == 'a' && made[1] == 'a' : made[0] == 'b' && made[1] == 'c');
        an_llama_close(m);
        o.adapter = junk;
        CHECK(!an_llama_open(&o, err, sizeof(err)) && strstr(err, "adapter test_llama.txt") && strstr(err, "fake: not an adapter"));
        o.adapter = out;
        o.library = older;
        CHECK(!an_llama_open(&o, err, sizeof(err)) && strstr(err, "llama_adapter_lora_init"));
    }
    an_remove(out);
}

/* Opened for its vocabulary alone: the same tokens, and nothing to run. */
static void test_words(const char *lib, const char *older, const char *gguf, const char *junk)
{
    const an_backend *b = &AN_BACKEND_LLAMA;
    char err[600] = "";
    int32_t full[100], words[100];
    int8_t learn[100];
    an_turn t[2] = {{"user", "why?"}, {"assistant", "so"}};
    an_llama_opts o;
    memset(&o, 0, sizeof(o));
    o.library = lib, o.gguf = gguf;
    o.device = "Vulkan7", o.adapter = junk; /* neither is looked at */
    an_llama_model *w = an_llama_open_words(&o, err, sizeof(err)), *m = open_model(lib, gguf, NULL, 0, err, sizeof(err));
    CHECK(w && m);
    if (w && m) {
        CHECK(b->vocab(w) == 257 && b->tokenize(w, "abc", 3, words, 100) == b->tokenize(m, "abc", 3, full, 100) && words[2] == 'c');
        int n = an_llama_chat(w, t, 2, words, learn, 100, err, sizeof(err));
        CHECK(n > 0 && n == an_llama_chat(m, t, 2, full, learn, 100, err, sizeof(err)) && memcmp(words, full, (size_t)n * sizeof(int32_t)) == 0);
        CHECK(b->session_new(w) == NULL);
        void *s = b->session_new(m);
        CHECK(s != NULL);
        b->session_free(s);
    }
    an_llama_close(w), an_llama_close(m);
    /* a model that loads but does not compute is of use for its words, and so
     * is one whose weights this computer has no room for: they are not loaded */
    static const char *const kinds[] = {"GGUFx...", "GGUFv..."};
    for (int k = 0; k < 2; k++) {
        FILE *f = fopen("test_llama_w.gguf", "wb");
        CHECK(f && fwrite(kinds[k], 1, 8, f) == 8);
        if (f) fclose(f);
        CHECK(refused(lib, "test_llama_w.gguf", NULL, k ? "fake: no memory for the weights" : "does not run"));
        o.gguf = "test_llama_w.gguf";
        w = an_llama_open_words(&o, err, sizeof(err));
        CHECK(w != NULL);
        an_llama_close(w);
        remove("test_llama_w.gguf");
    }
    o.gguf = junk;
    CHECK(!an_llama_open_words(&o, err, sizeof(err)) && strstr(err, "fake: not a GGUF file"));
    o.gguf = gguf, o.library = older;
    CHECK(!an_llama_open_words(&o, err, sizeof(err)) && strstr(err, "settings in a way"));
    CHECK(!an_llama_open_words(NULL, err, sizeof(err)) && strstr(err, "are needed"));
}

int main(int argc, char **argv)
{
    const an_backend *b = &AN_BACKEND_LLAMA;
    const char *gguf = "test_llama_\xC3\xA9.gguf", *junk = "test_llama.txt", *broken = "test_llama_x.gguf";
    char err[600];
    if (argc < 5) {
        fprintf(stderr, "usage: test_llama LIBRARY OLDER_LIBRARY LIBRARY_WITH_A_FUNCTION_MISSING LIBRARY_THAT_TRAINS\n");
        return 2;
    }
    FILE *f = an_fopen(gguf, "wb");
    CHECK(f && fwrite("GGUF....", 1, 8, f) == 8);
    if (f) fclose(f);
    f = fopen(junk, "wb");
    CHECK(f && fwrite("hello...", 1, 8, f) == 8);
    if (f) fclose(f);

    /* whatever is wrong is said, not guessed around */
    CHECK(refused("no/such/library", gguf, NULL, "cannot open the library"));
    CHECK(refused(argv[2], gguf, NULL, "settings in a way"));
    CHECK(refused(argv[3], gguf, NULL, "llama_get_logits_ith"));
    CHECK(refused(argv[1], junk, NULL, "fake: not a GGUF file"));
    CHECK(refused(argv[1], "missing.gguf", NULL, "fake: not a GGUF file"));
    CHECK(refused(argv[1], gguf, "Vulkan7", "FakeGPU0"));
    f = fopen(broken, "wb");
    CHECK(f && fwrite("GGUFx...", 1, 8, f) == 8);
    if (f) fclose(f);
    CHECK(refused(argv[1], broken, NULL, "does not run: fake: cannot compute"));
    remove(broken);
    CHECK(refused(NULL, gguf, NULL, "are needed"));
    CHECK(refused(argv[1], NULL, NULL, "are needed"));
    test_tuning(argv[1], argv[2], argv[4], gguf, junk);
    test_masks(argv[4], gguf);
    test_chat(argv[1], gguf);
    test_words(argv[1], argv[2], gguf, junk);

    opener two[2];
    memset(two, 0, sizeof(two));
    two[0].gguf = junk;
    two[0].why = "fake: not a GGUF file";
    two[1].gguf = gguf;
    two[0].lib = two[1].lib = argv[1];
    for (int i = 0; i < 2; i++) CHECK(an_thread_start(&two[i].t, open_often, &two[i]) == 0);
    for (int i = 0; i < 2; i++) an_thread_join(&two[i].t);
    CHECK(two[0].wrong == 0 && two[1].wrong == 0);

    an_llama_model *m = open_model(argv[1], gguf, NULL, 600, err, sizeof(err));
    if (!m) fprintf(stderr, "%s\n", err);
    CHECK(m != NULL);
    if (!m) return t_report("llama");
    CHECK(b->vocab(m) == 257 && b->ctx(m) == 600);

    /* what the planner is told: 6 MB of weights in the 4-bit class, and a
     * cache for 4 of the 16 heads */
    an_model d;
    b->describe(m, &d);
    CHECK(an_model_validate(&d, err, sizeof(err)) == 0);
    CHECK(strcmp(d.name, "fake 10M Q4_K") == 0 && d.bits == 4 && an_model_weight_bytes(&d) == 6000000);
    CHECK(d.n_layers == 12 && d.d_model == 256 && an_model_kv_bytes(&d, 1) == 2u * 12 * 256 * 2);
    CHECK(an_model_session_bytes(&d, 1) == an_model_kv_bytes(&d, 1) + 128u * (257 + 8 * 1024) * 4 + (56u << 20));
    /* heads that are wider than their share of the model */
    f = fopen(broken, "wb");
    CHECK(f && fwrite("GGUFw...", 1, 8, f) == 8);
    if (f) fclose(f);
    an_llama_model *wide = open_model(argv[1], broken, NULL, 600, err, sizeof(err));
    CHECK(wide != NULL);
    if (wide) {
        an_model dw;
        b->describe(wide, &dw);
        CHECK(dw.d_model == 4 * (128 + 96) / 2 && dw.session_bytes == d.session_bytes);
        an_llama_close(wide);
    }
    remove(broken);

    /* text in, text out, stopping where the text ends */
    int32_t in[600], out[64];
    an_gen_timing tm;
    CHECK(b->tokenize(m, "abc", 3, in, 600) == 3 && in[0] == 'a' && in[2] == 'c');
    CHECK(b->tokenize(m, "abc", 3, in, 2) == -1);
    CHECK(an_generate(b, m, in, 3, 5, 2, out, &tm) == 0 && tm.n_out == 5 && out[0] == 'd' && out[4] == 'h');
    in[0] = 'x';
    CHECK(an_generate(b, m, in, 1, 20, 0, out, &tm) == 0 && tm.n_out == 3); /* y z end */
    CHECK(out[2] == 256 && b->is_end(m, 256) && !b->is_end(m, 'z'));
    char piece[8];
    CHECK(b->piece(m, 'q', piece, sizeof(piece)) == 1 && piece[0] == 'q');
    CHECK(b->piece(m, 256, piece, sizeof(piece)) == 0);
    CHECK(b->piece(m, 'q', piece, 0) == -1 && b->piece(m, 257, piece, 8) == -1 && b->piece(m, -1, piece, 8) == -1);

    /* sessions are separate, and bad input stops before the library sees it */
    void *s1 = b->session_new(m), *s2 = b->session_new(m);
    CHECK(s1 && s2);
    CHECK(b->next_token(s1) == -1); /* nothing evaluated yet */
    int32_t t1 = 'a', t2 = 'm', bad = 257;
    CHECK(b->eval(s1, &t1, 1) == 0 && b->eval(s2, &t2, 1) == 0);
    CHECK(b->next_token(s1) == 'b' && b->next_token(s2) == 'n');
    CHECK(b->eval(s1, &bad, 1) == -1 && b->eval(s1, &t1, 0) == -1);
    bad = -1;
    CHECK(b->eval(s1, &bad, 1) == -1);
    for (int i = 0; i < 600; i++) in[i] = 'a' + i % 20;
    CHECK(b->eval(s1, in, 600) == -1 && b->eval(s1, in, 599) == 0 && b->eval(s1, in, 1) == -1); /* full */
    b->session_free(s1);
    b->session_free(s2);
    an_llama_close(m);

    /* more tokens at once than the library takes, on the GPU this time */
    m = open_model(argv[1], gguf, "FakeGPU0", 0, err, sizeof(err));
    CHECK(m && b->ctx(m) == 4096);
    if (m) {
        int32_t *many = (int32_t *)malloc(4096 * sizeof(int32_t));
        void *s = b->session_new(m);
        CHECK(many && s);
        for (int i = 0; many && i < 4096; i++) many[i] = 'a' + i % 7;
        CHECK(many && b->eval(s, many, 4096) == 0 && b->next_token(s) == 'a' + 4095 % 7 + 1);
        b->session_free(s);
        s = b->session_new(m); /* small steps are ready to go, whatever their size */
        for (int n = 1; many && n <= 8; n++) CHECK(b->eval(s, many, n) == 0);
        b->session_free(s);
        free(many);
        b->describe(m, &d);
        CHECK(strstr(d.name, " gpu") != NULL);
        an_llama_close(m);
    }
    m = open_model(argv[1], gguf, "cpu", 1000000, err, sizeof(err));
    CHECK(m && b->ctx(m) == 5000); /* no longer than the model was made for */

    /* through the daemon's tool */
    if (m) {
        an_policy_set p;
        an_system sys;
        an_toolbox tb;
        an_sb res;
        an_jdoc *pol = parse("{\"agents\":[{\"name\":\"a\",\"grants\":[{\"capability\":\"infer.run\",\"effect\":\"allow\"}]}]}");
        an_sb_init(&res);
        CHECK(pol && an_policy_from_json(an_jdoc_root(pol), &p, err, sizeof(err)) == 0);
        CHECK(an_profile_get("laptop-unified", &sys, err, sizeof(err)) == 0);
        an_toolbox_init(&tb, &p, "a", &sys);
        tb.ctx.backend = b;
        tb.ctx.model = m;
        static const struct {
            const char *args, *want;
        } T[] = {
            {"{\"prompt\":\"hello\",\"n_out\":4}", "\"text\":\"pqrs\",\"tokens\":[112,113,114,115]"},
            {"{\"prompt\":\"wx\",\"n_out\":100}", "\"text\":\"yz\",\"tokens\":[121,122,256]"},
            {"{\"prompt\":\"~\",\"n_out\":3}", "\"text\":\"\x7f\\ufffd\\ufffd\",\"tokens\":[127,128,129]"}, /* bytes that are no text */
            {"{\"tokens\":[104,105],\"n_out\":2}", "\"text\":\"jk\""},
            {"{\"tokens\":[255],\"n_out\":3}", "\"text\":\"\\u0001\\u0002\",\"tokens\":[0,1,2]"}, /* a zero byte is dropped */
        };
        for (size_t i = 0; i < sizeof(T) / sizeof(T[0]); i++) {
            an_jdoc *a = parse(T[i].args);
            an_sb_clear(&res);
            CHECK(a && an_toolbox_call(&tb, "infer.generate", an_jdoc_root(a), &res, err, sizeof(err)) == AN_CALL_OK);
            CHECK(res.buf && strstr(res.buf, T[i].want));
            an_jdoc_free(a);
        }
        an_jdoc *empty = parse("{\"prompt\":\"\",\"n_out\":2}");
        CHECK(empty && an_toolbox_call(&tb, "infer.generate", an_jdoc_root(empty), &res, err, sizeof(err)) == AN_CALL_FAILED);
        an_jdoc_free(empty);
        empty = parse("{\"prompt\":\"a\",\"tokens\":[1],\"n_out\":2}");
        CHECK(empty && an_toolbox_call(&tb, "infer.generate", an_jdoc_root(empty), &res, err, sizeof(err)) == AN_CALL_FAILED);
        an_jdoc_free(empty);
        an_jdoc_free(pol);
        an_sb_free(&res);
        an_llama_close(m);
    }
#if defined(_WIN32)
    _wremove(L"test_llama_\u00e9.gguf");
#else
    remove(gguf);
#endif
    remove(junk);
    return t_report("llama");
}
