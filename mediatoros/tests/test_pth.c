/* A weights file as PyTorch writes it, read without PyTorch (pth.c): the
 * tiny codec of tests/tiny_codec.pth, and files that are not what they say. */
#include "../src/pth.h"
#include "../src/files.h"
#include "codec_expect.h"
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

/* Where `what` stands in b, or -1. */
static long find(const unsigned char *b, size_t len, const char *what, size_t from)
{
    size_t n = strlen(what);
    for (size_t i = from; i + n <= len; i++)
        if (memcmp(b + i, what, n) == 0) return (long)i;
    return -1;
}

static void put32(unsigned char *p, unsigned long v)
{
    p[0] = (unsigned char)(v & 255), p[1] = (unsigned char)(v >> 8 & 255), p[2] = (unsigned char)(v >> 16 & 255), p[3] = (unsigned char)(v >> 24 & 255);
}

static void as_it_is(const unsigned char *b, size_t len, const char *path)
{
    char err[300] = "";
    an_pth *p = an_pth_read(b, len, err, sizeof(err));
    const an_pth_tensor *t;
    const int shape[3] = TINY_ONE_SHAPE;
    long v[8];
    CHECK(p != NULL);
    if (!p) {
        fprintf(stderr, "%s\n", err);
        return;
    }
    CHECK(an_pth_count(p) == TINY_TENSORS); /* the one of whole numbers is not handed out */
    CHECK(an_pth_find(p, "extra.steps_seen") == NULL);
    CHECK(an_pth_at(p, -1) == NULL && an_pth_at(p, TINY_TENSORS) == NULL);
    t = an_pth_at(p, 0);
    CHECK(t && strcmp(t->name, "encoder.block.0.weight_g") == 0 && t->dims == 3 && t->count == 2);
    t = an_pth_find(p, TINY_ONE);
    CHECK(t && t->dims == 3 && t->shape[0] == shape[0] && t->shape[1] == shape[1] && t->shape[2] == shape[2]);
    CHECK(t && t->count == (size_t)(shape[0] * shape[1] * shape[2]));
    for (int i = 0; t && i < 6; i++) CHECK(t->data[i] == TINY_ONE_FIRST[i]);
    t = an_pth_find(p, TINY_SHARED);
    for (int i = 0; t && i < 6; i++) CHECK(t->data[i] == TINY_SHARED_FIRST[i]);
    CHECK(t != NULL);
    t = an_pth_find(p, TINY_LAST);
    CHECK(t && t->dims == 1 && t->count == 1 && t->data[0] == TINY_LAST_FIRST[0]);
    CHECK(an_pth_find(p, "encoder.block.0") == NULL);

    CHECK(an_pth_numbers(p, "sample_rate", v, 8) == 1 && v[0] == TINY_RATE);
    CHECK(an_pth_numbers(p, "encoder_rates", v, 8) == 2 && v[0] == 2 && v[1] == 3);
    CHECK(an_pth_numbers(p, "decoder_rates", v, 8) == 2 && v[0] == 3 && v[1] == 2);
    CHECK(an_pth_numbers(p, "encoder_rates", v, 1) == -1);
    CHECK(an_pth_numbers(p, "kwargs", v, 8) == 0); /* not numbers */
    CHECK(an_pth_numbers(p, "nothing", v, 8) == 0);
    an_pth_free(p);

    /* the same from the file */
    p = an_pth_open(path, err, sizeof(err));
    CHECK(p && an_pth_count(p) == TINY_TENSORS);
    t = p ? an_pth_find(p, TINY_ONE) : NULL;
    CHECK(t && t->data[5] == TINY_ONE_FIRST[5]);
    an_pth_free(p);
    err[0] = '\0';
    CHECK(an_pth_open("no-such-file.pth", err, sizeof(err)) == NULL && strstr(err, "no-such-file.pth"));
    an_pth_free(NULL);
}

/* A copy that lies one byte askew in memory: the numbers are the same. */
static void askew(const unsigned char *b, size_t len)
{
    unsigned char *c = (unsigned char *)malloc(len + 8);
    char err[300];
    for (int shift = 1; c && shift < 4; shift++) {
        an_pth *p;
        const an_pth_tensor *t;
        memcpy(c + shift, b, len);
        p = an_pth_read(c + shift, len, err, sizeof(err));
        t = p ? an_pth_find(p, TINY_ONE) : NULL;
        CHECK(t && t->data[0] == TINY_ONE_FIRST[0] && t->data[5] == TINY_ONE_FIRST[5]);
        t = p ? an_pth_find(p, TINY_SHARED) : NULL; /* a copy from further into what two tensors share */
        for (int i = 0; i < 6; i++) CHECK(t && t->data[i] == TINY_SHARED_FIRST[i]);
        an_pth_free(p);
    }
    free(c);
}

/* A tensor that is not laid out row after row, as one that was turned round
 * in PyTorch and saved so: its numbers would come out in another order, so it
 * is not handed out. */
static void test_layout(const unsigned char *b, size_t len)
{
    /* a size of 8, 4, 6 and after it, for each of the three, how far apart its neighbours lie: 24, 6, 1 */
    static const char SIZE[] = "K\x08K\x04K\x06\x87", APART[] = "K\x18K\x06K\x01\x87";
    unsigned char *c = (unsigned char *)malloc(len);
    char err[300];
    long at;
    an_pth *p;
    if (!c) return;
    memcpy(c, b, len);
    at = find(c, len, SIZE, 0);
    if (at > 0) at = find(c, len, APART, (size_t)at);
    CHECK(at > 0 && at - find(c, len, SIZE, 0) < 16);
    if (at > 0) {
        c[at + 3] = 7; /* 24, 7, 1: with a gap */
        p = an_pth_read(c, len, err, sizeof(err));
        CHECK(p && an_pth_count(p) == TINY_TENSORS - 1);
        an_pth_free(p);
        c[at + 1] = 1, c[at + 3] = 8, c[at + 5] = 32; /* 1, 8, 32: column after column */
        p = an_pth_read(c, len, err, sizeof(err));
        CHECK(p && an_pth_count(p) == TINY_TENSORS - 1);
        an_pth_free(p);
        c[at + 1] = 24, c[at + 3] = 6, c[at + 5] = 1;
        p = an_pth_read(c, len, err, sizeof(err));
        CHECK(p && an_pth_count(p) == TINY_TENSORS);
        an_pth_free(p);
    }
    free(c);
}

/* Over the 33 bytes with which the pickle names torch._utils._rebuild_tensor_v2:
 * another name, filled up with spaces to the same length. */
static void other_name(unsigned char *at, const char *module, const char *name)
{
    char text[40];
    snprintf(text, sizeof(text), "c%s\n%-*s\n", module, (int)(30 - strlen(module)), name);
    memcpy(at, text, 33);
}

/* Reads a changed copy and says whether it was taken; the message goes to err. */
static int taken(const unsigned char *b, size_t len, char *err, size_t errlen)
{
    an_pth *p;
    err[0] = '\0';
    p = an_pth_read(b, len, err, errlen);
    if (p) {
        an_pth_free(p);
        return 1;
    }
    CHECK(err[0] != '\0'); /* a refusal says why */
    return 0;
}

static void not_what_it_says(const unsigned char *b, size_t len)
{
    unsigned char *c = (unsigned char *)malloc(len);
    char err[300];
    long at, pickle, pickle_end;
    if (!c) return;

    /* cut short anywhere: refused, and nothing read past the end */
    for (size_t cut = 0; cut < len; cut += cut + 300 < len ? 97 : 1) {
        unsigned char *exact = (unsigned char *)malloc(cut ? cut : 1); /* so that a read past it is seen by the tools that look */
        memcpy(exact, b, cut);
        CHECK(!taken(exact, cut, err, sizeof(err)));
        free(exact);
    }
    CHECK(!taken(NULL, 0, err, sizeof(err)));

    /* the short form of the end says "see the long form": the same file */
    memcpy(c, b, len);
    c[len - 22 + 8] = c[len - 22 + 9] = c[len - 22 + 10] = c[len - 22 + 11] = 0xFF;
    put32(c + len - 22 + 12, 0xFFFFFFFFul);
    put32(c + len - 22 + 16, 0xFFFFFFFFul);
    CHECK(taken(c, len, err, sizeof(err)));
    c[len - 22 - 20] ^= 1; /* and the pointer to the long form is broken */
    CHECK(!taken(c, len, err, sizeof(err)));

    /* an entry that says it is packed */
    memcpy(c, b, len);
    at = find(c, len, "PK\x01\x02", 0);
    CHECK(at > 0);
    if (at > 0) {
        c[at + 10] = 8;
        CHECK(!taken(c, len, err, sizeof(err)));
    }

    /* numbers stored the other way round */
    memcpy(c, b, len);
    at = find(c, len, "little", 0);
    CHECK(at > 0);
    if (at > 0) {
        memcpy(c + at, "bigend", 6);
        CHECK(!taken(c, len, err, sizeof(err)) && strstr(err, "other way round"));
    }

    /* a tensor whose numbers are not all there: the entry of the first is said to be empty */
    memcpy(c, b, len);
    at = find(c, len, "tiny_codec/data/17PK", (size_t)find(c, len, "PK\x01\x02", 0));
    CHECK(at > 46);
    if (at > 46) {
        put32(c + at - 46 + 20, 0);
        put32(c + at - 46 + 24, 0);
        CHECK(!taken(c, len, err, sizeof(err)) && strstr(err, "not in it"));
    }

    /* a pickle may name anything, and Python would run it: here only the few names of a weights file pass */
    memcpy(c, b, len);
    at = find(c, len, "ctorch._utils\n_rebuild_tensor_v2\n", 0);
    CHECK(at > 0);
    if (at > 0) {
        other_name(c + at, "builtins", "eval");
        CHECK(!taken(c, len, err, sizeof(err)) && strstr(err, "builtins.eval"));
        other_name(c + at, "os", "system");
        CHECK(!taken(c, len, err, sizeof(err)) && strstr(err, "os.system"));
        other_name(c + at, "torch._utils", "_rebuild_tensor_v3");
        CHECK(!taken(c, len, err, sizeof(err)) && strstr(err, "torch._utils._rebuild_tensor_v3"));
        /* a name that passes, from somewhere else, does not */
        other_name(c + at, "torch._utilz", "_rebuild_tensor_v2");
        CHECK(!taken(c, len, err, sizeof(err)) && strstr(err, "torch._utilz._rebuild_tensor_v2"));
        other_name(c + at, "collections", "OrderedDict"); /* a name that passes, but not for making a tensor */
        CHECK(!taken(c, len, err, sizeof(err)));
        other_name(c + at, "torch._utils", "_rebuild_tensor_v2");
        CHECK(taken(c, len, err, sizeof(err)));
    }
    memcpy(c, b, len);
    at = find(c, len, "ccollections\nOrderedDict\n", 0);
    CHECK(at > 0);
    if (at > 0) {
        memcpy(c + at, "ccollections\nOrderedDicz\n", 25);
        CHECK(!taken(c, len, err, sizeof(err)) && strstr(err, "collections.OrderedDicz"));
        memcpy(c + at, "ccollectionz\nOrderedDict\n", 25);
        CHECK(!taken(c, len, err, sizeof(err)) && strstr(err, "collectionz.OrderedDict"));
    }

    /* any byte of the pickle changed: taken or refused, never a crash */
    pickle = find(b, len, "\x80\x02}", 0);
    pickle_end = find(b, len, "PK\x07\x08", 0);
    CHECK(pickle > 0 && pickle_end > pickle + 5000);
    if (pickle > 0 && pickle_end > pickle) {
        static const unsigned char WITH[] = {0x00, 0xFF, '.', 'c', 'R', 'b', 'Q', 'u', 't', '(', 'h', 'q', 'X', 0x8a};
        int refused = 0, tried = 0;
        memcpy(c, b, len);
        for (long i = pickle; i < pickle_end; i += 37)
            for (size_t w = 0; w < sizeof(WITH); w++) {
                unsigned char was = c[i];
                if (was == WITH[w]) continue;
                c[i] = WITH[w];
                refused += !taken(c, len, err, sizeof(err));
                tried++;
                c[i] = was;
            }
        printf("pth: of %d changed bytes, %d made it no weights file\n", tried, refused);
        CHECK(refused > tried / 4 && refused < tried); /* a changed letter in a name is still a file */
    }
    free(c);
}

/* tests/loop.pth: its settings hold themselves nine times, with "early" in
 * them and "late" after them. Each is found, once. A reader that went
 * through the settings again at each place would fill its list with "early"
 * and never come to "late"; with more of them it would not end. */
static void holds_itself(const char *path)
{
    char err[300] = "";
    long v[8];
    an_pth *p = an_pth_open(path, err, sizeof(err));
    CHECK(p != NULL);
    if (!p) {
        fprintf(stderr, "%s\n", err);
        return;
    }
    CHECK(an_pth_count(p) == 1 && an_pth_find(p, "w") && an_pth_find(p, "w")->count == 4);
    CHECK(an_pth_numbers(p, "early", v, 8) == 1 && v[0] == 1);
    CHECK(an_pth_numbers(p, "late", v, 8) == 1 && v[0] == 5);
    an_pth_free(p);
}

int main(int argc, char **argv)
{
    size_t len = 0;
    unsigned char *b;
    if (argc < 3) {
        fprintf(stderr, "usage: test_pth tests/tiny_codec.pth tests/loop.pth\n");
        return 2;
    }
    holds_itself(argv[2]);
    b = whole(argv[1], &len);
    CHECK(b && len == TINY_BYTES);
    if (b && len == TINY_BYTES) {
        as_it_is(b, len, argv[1]);
        askew(b, len);
        test_layout(b, len);
        not_what_it_says(b, len);
    }
    free(b);
    return t_report("pth");
}
