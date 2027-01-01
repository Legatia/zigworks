/* A weights file in the safetensors format (safetensors.c): written and read
 * back, each kind of number, and files that are not what they say. */
#include "../src/safetensors.h"
#include "../src/files.h"
#include "t.h"

#include <stdint.h>
#include <stdlib.h>

/* A file in memory, in a piece of exactly its size, so that a build that
 * watches memory sees a read past its end: eight bytes of length, the list,
 * the numbers. */
static unsigned char *build(const char *head, const void *data, size_t n, size_t *len)
{
    size_t h = strlen(head);
    unsigned char *b = (unsigned char *)malloc(8 + h + n + (h + n == 0));
    if (!b) return NULL;
    for (int i = 0; i < 8; i++) b[i] = (unsigned char)((uint64_t)h >> (8 * i) & 255);
    memcpy(b + 8, head, h);
    if (n) memcpy(b + 8 + h, data, n);
    *len = 8 + h + n;
    return b;
}

/* 1 when the file is refused and the reason holds `why`. */
static int refused(const char *head, const void *data, size_t n, const char *why)
{
    char err[300] = "";
    size_t len = 0;
    unsigned char *b = build(head, data, n, &len);
    an_st *s = b ? an_st_read(b, len, err, sizeof(err)) : NULL;
    int ok = b && !s && strstr(err, why) != NULL && strstr(err, "not a safetensors file: ") == err;
    if (!ok) fprintf(stderr, "  for %.70s: \"%s\"\n", head, s ? "(it was taken)" : err);
    an_st_close(s);
    free(b);
    return ok;
}

/* The file read, or NULL; *keep is to be freed after the close. */
static an_st *taken(const char *head, const void *data, size_t n, unsigned char **keep)
{
    char err[300] = "";
    size_t len = 0;
    an_st *s;
    *keep = build(head, data, n, &len);
    s = *keep ? an_st_read(*keep, len, err, sizeof(err)) : NULL;
    if (!s) fprintf(stderr, "  for %.70s: \"%s\"\n", head, err);
    return s;
}

#define F32_AT(a, b) "{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[" #a "," #b "]}"

static void there_and_back(void)
{
    static const float a[6] = {1, -2.5f, 3, 4, 5, 6e-30f}, one[1] = {7}, deep[12] = {0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11};
    const an_st_out out[4] = {
        {"blocks.0.self_attn.q.lora_A.weight", 2, {2, 3}, a},
        {"alpha", 0, {0}, one},
        {"nothing", 1, {0}, NULL},
        {"conv \"3d\" \xc3\xa4", 5, {2, 1, 2, 1, 3}, deep},
    };
    const an_st_text notes[2] = {{"format", "pt"}, {"made by", "a \"test\"\n"}};
    char err[300] = "", text[40];
    float got[12];
    an_st *s;
    const an_st_tensor *t;
    FILE *f;
    unsigned char first[40];

    CHECK(an_st_write("back.safetensors", notes, 2, out, 4, err, sizeof(err)) == 0);
    s = an_st_open("back.safetensors", err, sizeof(err));
    CHECK(s != NULL);
    if (!s) {
        fprintf(stderr, "%s\n", err);
        return;
    }
    CHECK(an_st_count(s) == 4);
    CHECK(an_st_at(s, -1) == NULL && an_st_at(s, 4) == NULL);
    for (int i = 0; i < 4; i++) { /* in the order written, and found by name */
        t = an_st_at(s, i);
        CHECK(t && strcmp(t->name, out[i].name) == 0 && an_st_find(s, out[i].name) == t);
        CHECK(t && t->type == AN_ST_F32 && t->dims == out[i].dims && t->bytes == t->count * 4);
        for (int k = 0; t && k < t->dims; k++) CHECK(t->shape[k] == out[i].shape[k]);
    }
    t = an_st_find(s, "blocks.0.self_attn.q.lora_A.weight");
    CHECK(t && t->count == 6 && an_st_floats(t, 0, 6, got) == 0 && memcmp(got, a, sizeof(a)) == 0);
    CHECK(t && an_st_floats(t, 4, 2, got) == 0 && got[0] == 5 && got[1] == 6e-30f);
    CHECK(t && an_st_floats(t, 6, 0, got) == 0);  /* none, from the end */
    CHECK(t && an_st_floats(t, 5, 2, got) == -1); /* more than it has */
    CHECK(t && an_st_floats(t, 7, 0, got) == -1);
    CHECK(t && an_st_floats(t, 1, UINT64_MAX, got) == -1);
    t = an_st_find(s, "alpha");
    CHECK(t && t->dims == 0 && t->count == 1 && an_st_floats(t, 0, 1, got) == 0 && got[0] == 7);
    t = an_st_find(s, "nothing");
    CHECK(t && t->count == 0 && t->bytes == 0 && an_st_floats(t, 0, 0, got) == 0);
    t = an_st_find(s, "conv \"3d\" \xc3\xa4");
    CHECK(t && t->count == 12 && an_st_floats(t, 0, 12, got) == 0 && memcmp(got, deep, sizeof(deep)) == 0);
    CHECK(an_st_find(s, "blocks.0") == NULL && an_st_find(s, "") == NULL && an_st_find(s, NULL) == NULL);
    CHECK(an_st_find(s, "__metadata__") == NULL); /* the notes are no tensor */
    CHECK(an_st_note(s, "format", text, sizeof(text)) == 0 && strcmp(text, "pt") == 0);
    CHECK(an_st_note(s, "made by", text, sizeof(text)) == 0 && strcmp(text, "a \"test\"\n") == 0);
    CHECK(an_st_note(s, "made by", text, 5) == -1); /* it does not fit */
    CHECK(an_st_note(s, "made", text, sizeof(text)) == -1 && an_st_note(s, NULL, text, sizeof(text)) == -1);
    an_st_close(s);

    /* as the format's own library writes it: the notes first, and the list
     * filled up with spaces so that the numbers start at a multiple of eight */
    f = an_fopen("back.safetensors", "rb");
    CHECK(f && fread(first, 1, 40, f) == 40 && memcmp(first + 8, "{\"__metadata__\":{\"format\":", 26) == 0);
    CHECK(first[0] % 8 == 0);
    if (f) fclose(f);

    /* nothing in it at all */
    CHECK(an_st_write("none.safetensors", NULL, 0, NULL, 0, err, sizeof(err)) == 0);
    s = an_st_open("none.safetensors", err, sizeof(err));
    CHECK(s && an_st_count(s) == 0 && an_st_find(s, "a") == NULL && an_st_note(s, "format", text, sizeof(text)) == -1);
    an_st_close(s);
    an_st_close(NULL);
}

static void not_written(void)
{
    static const float a[2] = {1, 2};
    const an_st_out twice[2] = {{"a", 1, {2}, a}, {"a", 1, {2}, a}};
    const an_st_out bad_name[1] = {{"a\xff", 1, {2}, a}}, no_name[1] = {{"", 1, {2}, a}}, null_name[1] = {{NULL, 1, {2}, a}};
    const an_st_out notes_name[1] = {{"__metadata__", 1, {2}, a}}, deep[1] = {{"a", 9, {1, 1, 1, 1, 1, 1, 1, 1}, a}};
    const an_st_out good[1] = {{"a", 1, {2}, a}};
    const an_st_text same[2] = {{"k", "1"}, {"k", "2"}}, bad_text[1] = {{"k", "\xc3"}}, no_text[1] = {{"k", NULL}};
    char err[300] = "";
    an_remove("no.safetensors"); /* one that a failed run left would fail every run after it */
    CHECK(an_st_write("no.safetensors", NULL, 0, twice, 2, err, sizeof(err)) == -1 && strstr(err, "\"a\" is there twice"));
    CHECK(an_st_write("no.safetensors", NULL, 0, bad_name, 1, err, sizeof(err)) == -1 && strstr(err, "no name that can be written"));
    CHECK(an_st_write("no.safetensors", NULL, 0, no_name, 1, err, sizeof(err)) == -1);
    CHECK(an_st_write("no.safetensors", NULL, 0, null_name, 1, err, sizeof(err)) == -1);
    CHECK(an_st_write("no.safetensors", NULL, 0, notes_name, 1, err, sizeof(err)) == -1);
    CHECK(an_st_write("no.safetensors", NULL, 0, deep, 1, err, sizeof(err)) == -1 && strstr(err, "too many dimensions"));
    CHECK(an_st_write("no.safetensors", same, 2, good, 1, err, sizeof(err)) == -1 && strstr(err, "the note \"k\" is there twice"));
    CHECK(an_st_write("no.safetensors", bad_text, 1, good, 1, err, sizeof(err)) == -1 && strstr(err, "no text in UTF-8"));
    CHECK(an_st_write("no.safetensors", no_text, 1, good, 1, err, sizeof(err)) == -1);
    CHECK(an_name_free("no.safetensors") == 1); /* a refusal comes before the file is made */
    CHECK(an_st_write("no-such-folder/a.safetensors", NULL, 0, good, 1, err, sizeof(err)) == -1 && strstr(err, "cannot write no-such-folder/a.safetensors"));
}

/* Each kind of floating point, with the numbers at an odd address. */
static void kinds(void)
{
    char head[600];
    unsigned char data[33], *keep = NULL;
    const uint16_t halves[5] = {0x3C00, 0xC000, 0x7C00, 0x0001, 0x3555}, wide[2] = {0x3F80, 0xC000};
    const double tenth = 0.1;
    float got[5];
    an_st *s;
    const an_st_tensor *t;
    snprintf(head, sizeof(head), "%s",
             "{\"h\":{\"dtype\":\"F16\",\"shape\":[5],\"data_offsets\":[0,10]},"
             "\"b\":{\"dtype\":\"BF16\",\"shape\":[2,1],\"data_offsets\":[10,14]},"
             "\"d\":{\"dtype\":\"F64\",\"shape\":[1],\"data_offsets\":[14,22]},"
             "\"i\":{\"dtype\":\"I64\",\"shape\":[1],\"data_offsets\":[22,30],\"more\":[1,{}]},"
             "\"x\":{\"dtype\":\"F8_E4M3\",\"shape\":[3],\"data_offsets\":[30,33]}}");
    if (strlen(head) % 2 == 0) strcat(head, " "); /* eight bytes and an odd count: odd addresses */
    for (int i = 0; i < 5; i++) data[i * 2] = (unsigned char)(halves[i] & 255), data[i * 2 + 1] = (unsigned char)(halves[i] >> 8);
    for (int i = 0; i < 2; i++) data[10 + i * 2] = (unsigned char)(wide[i] & 255), data[11 + i * 2] = (unsigned char)(wide[i] >> 8);
    memcpy(data + 14, &tenth, 8);
    memset(data + 22, 1, 11);
    s = taken(head, data, sizeof(data), &keep);
    CHECK(s != NULL);
    if (s) {
        CHECK(an_st_count(s) == 5);
        t = an_st_find(s, "h");
        CHECK(t && t->type == AN_ST_F16 && an_st_floats(t, 0, 5, got) == 0);
        CHECK(got[0] == 1 && got[1] == -2 && isinf(got[2]) && got[2] > 0);
        CHECK(got[3] == 5.9604644775390625e-8f); /* the smallest there is: 2 to the -24th */
        CHECK(got[4] == 0.333251953125f);
        CHECK(t && an_st_floats(t, 3, 2, got) == 0 && got[1] == 0.333251953125f);
        t = an_st_find(s, "b");
        CHECK(t && t->type == AN_ST_BF16 && t->dims == 2 && an_st_floats(t, 0, 2, got) == 0 && got[0] == 1 && got[1] == -2);
        t = an_st_find(s, "d");
        CHECK(t && t->type == AN_ST_F64 && an_st_floats(t, 0, 1, got) == 0 && got[0] == 0.1f);
        t = an_st_find(s, "i"); /* whole numbers are handed out as they lie, and are no floats */
        CHECK(t && t->type == AN_ST_I64 && t->data && t->data[0] == 1 && t->bytes == 8 && an_st_floats(t, 0, 1, got) == -1);
        t = an_st_find(s, "x"); /* a kind not known: listed, and not handed out */
        CHECK(t && t->type == AN_ST_OTHER && t->data == NULL && t->bytes == 3 && t->count == 3 && an_st_floats(t, 0, 1, got) == -1);
    }
    an_st_close(s);
    free(keep);
}

static void taken_as_they_are(void)
{
    static const float f[3] = {1, 2, 3};
    unsigned char *keep = NULL;
    float got[1];
    an_st *s;
    s = taken("{}", NULL, 0, &keep);
    CHECK(s && an_st_count(s) == 0);
    an_st_close(s), free(keep);
    s = taken("{\"__metadata__\":{}}   ", NULL, 0, &keep); /* spaces after the list, as the library writes them */
    CHECK(s && an_st_count(s) == 0);
    an_st_close(s), free(keep);
    s = taken("{\"__metadata__\":null,\"a\":" F32_AT(0, 4) "}", f, 4, &keep); /* no notes, said so */
    CHECK(s && an_st_count(s) == 1 && an_st_note(s, "format", (char *)got, sizeof(got)) == -1);
    an_st_close(s), free(keep);
    /* listed in another order than they lie in, with ones of no size at the start, between and at the end */
    s = taken("{\"c\":" F32_AT(8, 12) ",\"e0\":{\"dtype\":\"F32\",\"shape\":[0],\"data_offsets\":[0,0]},\"a\":" F32_AT(0, 4)
              ",\"e1\":{\"dtype\":\"F16\",\"shape\":[3,0],\"data_offsets\":[4,4]},\"b\":" F32_AT(4, 8) ",\"e2\":{\"dtype\":\"F32\",\"shape\":[0,7],\"data_offsets\":[12,12]}}",
              f, 12, &keep);
    CHECK(s && an_st_count(s) == 6);
    CHECK(s && an_st_floats(an_st_find(s, "a"), 0, 1, got) == 0 && got[0] == 1);
    CHECK(s && an_st_floats(an_st_find(s, "b"), 0, 1, got) == 0 && got[0] == 2);
    CHECK(s && an_st_floats(an_st_find(s, "c"), 0, 1, got) == 0 && got[0] == 3);
    CHECK(s && strcmp(an_st_at(s, 0)->name, "c") == 0 && an_st_find(s, "e1")->count == 0);
    an_st_close(s), free(keep);
}

static void refusals(void)
{
    static const float f[3] = {1, 2, 3};
    char err[300] = "";
    unsigned char *b;
    size_t len;
    CHECK(an_st_read(NULL, 0, err, sizeof(err)) == NULL && strstr(err, "it is not there"));
    CHECK(an_st_read((const unsigned char *)"1234567", 7, err, sizeof(err)) == NULL && strstr(err, "too short"));
    b = build("{}", NULL, 0, &len);
    b[0] = 3; /* a list said to be longer than the file */
    CHECK(an_st_read(b, len, err, sizeof(err)) == NULL && strstr(err, "longer than the file"));
    memset(b, 255, 8);
    CHECK(an_st_read(b, len, err, sizeof(err)) == NULL && strstr(err, "longer than the file"));
    free(b);
    CHECK(refused("[]", NULL, 0, "does not begin as such a file does"));
    CHECK(refused(" {}", NULL, 0, "does not begin as such a file does")); /* the format says so: no room before it */
    CHECK(refused("{\"a\":", NULL, 0, "its list of contents cannot be read"));
    CHECK(refused("{} x", NULL, 0, "its list of contents cannot be read"));
    CHECK(refused("{\"a\":5}", NULL, 0, "\"a\" in its list lacks a kind, a shape or a place"));
    CHECK(refused("{\"a\":{\"shape\":[1],\"data_offsets\":[0,4]}}", f, 4, "lacks a kind"));
    CHECK(refused("{\"a\":{\"dtype\":5,\"shape\":[1],\"data_offsets\":[0,4]}}", f, 4, "lacks a kind"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":1,\"data_offsets\":[0,4]}}", f, 4, "lacks a kind"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1]}}", f, 4, "lacks a kind"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[0,4,4]}}", f, 4, "outside the file"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[0]}}", f, 4, "outside the file"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[4,0]}}", f, 4, "outside the file"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[0,8]}}", f, 4, "outside the file"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[-4,0]}}", f, 4, "outside the file"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[0,4.5]}}", f, 8, "outside the file"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[\"0\",4]}}", f, 4, "outside the file"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[-1],\"data_offsets\":[0,4]}}", f, 4, "a shape that is no row of counts"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1.5],\"data_offsets\":[0,4]}}", f, 4, "no row of counts"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[[1]],\"data_offsets\":[0,4]}}", f, 4, "no row of counts"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1,1,1,1,1,1,1,1,1],\"data_offsets\":[0,4]}}", f, 4, "more than 8 dimensions"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[2],\"data_offsets\":[0,4]}}", f, 4, "\"a\" is not the size its shape says"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[],\"data_offsets\":[0,8]}}", f, 8, "not the size its shape says"));
    CHECK(refused("{\"a\":{\"dtype\":\"F16\",\"shape\":[1,0],\"data_offsets\":[0,4]}}", f, 4, "not the size its shape says"));
    CHECK(refused("{\"a\":{\"dtype\":\"f32\",\"shape\":[2],\"data_offsets\":[0,4]},\"b\":" F32_AT(0, 4) "}", f, 4, "overlaps another tensor")); /* a kind not known has any size, and still its place */
    /* shapes that no count holds: 2 to the 106th numbers, and 2 to the 63rd of eight bytes each */
    CHECK(refused("{\"a\":{\"dtype\":\"U8\",\"shape\":[9007199254740991,9007199254740991],\"data_offsets\":[0,4]}}", f, 4, "a shape too large to count"));
    CHECK(refused("{\"a\":{\"dtype\":\"F64\",\"shape\":[9007199254740991,1024],\"data_offsets\":[0,4]}}", f, 4, "not the size its shape says"));
    /* and counts that JSON's numbers do not hold exactly: 2 to the 53rd plus one reads as 2 to the 53rd */
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[9007199254740993],\"data_offsets\":[0,4]}}", f, 4, "no row of counts"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[9007199254740992],\"data_offsets\":[0,4]}}", f, 4, "no row of counts"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[1],\"data_offsets\":[0,9007199254740993]}}", f, 4, "outside the file"));
    /* every byte after the list is some tensor's, and only one's */
    CHECK(refused("{\"a\":" F32_AT(0, 4) ",\"b\":" F32_AT(8, 12) "}", f, 12, "\"b\" overlaps another tensor, or room is left before it"));
    CHECK(refused("{\"a\":" F32_AT(4, 8) "}", f, 8, "\"a\" overlaps another tensor, or room is left before it"));
    CHECK(refused("{\"a\":{\"dtype\":\"F32\",\"shape\":[2],\"data_offsets\":[0,8]},\"b\":{\"dtype\":\"F32\",\"shape\":[2],\"data_offsets\":[4,12]}}", f, 12, "\"b\" overlaps"));
    CHECK(refused("{\"a\":" F32_AT(0, 4) ",\"b\":" F32_AT(0, 4) "}", f, 4, "overlaps"));
    CHECK(refused("{\"a\":" F32_AT(0, 4) "}", f, 8, "4 bytes at its end belong to no tensor"));
    CHECK(refused("{}", f, 1, "1 bytes at its end belong to no tensor"));
    CHECK(refused("{\"a\":" F32_AT(0, 4) ",\"a\":" F32_AT(4, 8) "}", f, 8, "\"a\" is in its list twice"));
    CHECK(refused("{\"__metadata__\":{\"k\":1}}", NULL, 0, "its notes are there twice, or are not texts by name"));
    CHECK(refused("{\"__metadata__\":{\"k\":\"1\",\"j\":\"2\",\"k\":\"3\"}}", NULL, 0, "each name once"));
    CHECK(refused("{\"__metadata__\":null,\"__metadata__\":{}}", NULL, 0, "its notes are there twice"));
    CHECK(refused("{\"__metadata__\":[\"k\"]}", NULL, 0, "its notes"));
    CHECK(refused("{\"__metadata__\":{},\"__metadata__\":{}}", NULL, 0, "its notes are there twice"));
    CHECK(refused("{\"__metadata__\":{\"k\":{\"dtype\":\"F32\"}}}", NULL, 0, "its notes"));
}

/* Whatever is handed out lies inside the file, and can be read to its end. */
static int sound(const an_st *s, const unsigned char *b, size_t len)
{
    float one;
    int ok = 1;
    for (int i = 0; i < an_st_count(s); i++) {
        const an_st_tensor *t = an_st_at(s, i);
        if (!t->name || an_st_find(s, t->name) != t) ok = 0;
        if (t->data && (t->data < b + 8 || t->bytes > len || t->data > b + len - t->bytes)) ok = 0;
        if (t->data && t->type <= AN_ST_F64 && t->count && (an_st_floats(t, 0, 1, &one) != 0 || an_st_floats(t, t->count - 1, 1, &one) != 0)) ok = 0;
    }
    return ok;
}

static void damaged(void)
{
    static const unsigned char in[] = {0, 1, 255, 128, '"', '{', '}', '[', ']', ',', ':', '0', '9', '-', ' ', 'e', '\\'};
    static const float f[4] = {1, 2, 3, 4};
    const char *head = "{\"__metadata__\":{\"format\":\"pt\"},\"a.weight\":{\"dtype\":\"F32\",\"shape\":[1,2],\"data_offsets\":[0,8]},"
                       "\"b\":{\"dtype\":\"F16\",\"shape\":[2,2],\"data_offsets\":[8,16]}}";
    char err[300];
    size_t len = 0;
    unsigned char *good = build(head, f, 16, &len), *b;
    int opened = 0, turned_down = 0;
    an_st *s;
    CHECK(good != NULL);
    if (!good) return;
    s = an_st_read(good, len, err, sizeof(err));
    CHECK(s && an_st_count(s) == 2 && sound(s, good, len));
    an_st_close(s);
    /* cut short anywhere, it is refused: every byte is some tensor's */
    for (size_t n = 0; n < len; n++) {
        b = (unsigned char *)malloc(n + 1);
        if (!b) break;
        memcpy(b, good, n);
        s = an_st_read(b, n, err, sizeof(err));
        if (s) turned_down = -1000000;
        an_st_close(s);
        free(b);
    }
    CHECK(turned_down == 0);
    /* a byte longer too */
    b = (unsigned char *)malloc(len + 1);
    if (b) {
        memcpy(b, good, len);
        b[len] = 0;
        s = an_st_read(b, len + 1, err, sizeof(err));
        CHECK(s == NULL && strstr(err, "1 bytes at its end"));
        an_st_close(s);
        free(b);
    }
    /* one byte of the length or the list changed: refused, or what is handed out still lies in the file */
    b = (unsigned char *)malloc(len);
    for (size_t at = 0; b && at < 8 + strlen(head); at++) {
        for (size_t k = 0; k < sizeof(in) + 2; k++) {
            memcpy(b, good, len);
            b[at] = k < sizeof(in) ? in[k] : (unsigned char)(good[at] ^ (k == sizeof(in) ? 1 : 0x20));
            if (b[at] == good[at]) continue;
            err[0] = 0;
            s = an_st_read(b, len, err, sizeof(err));
            if (s) {
                opened++;
                if (!sound(s, b, len)) {
                    FAIL("a damaged file was taken, and what it hands out is not in the file");
                    fprintf(stderr, "  byte %d set to %d\n", (int)at, b[at]);
                }
            } else {
                turned_down++;
                if (strstr(err, "not a safetensors file: ") != err) FAIL("a refusal without its reason");
            }
            an_st_close(s);
        }
    }
    free(b);
    free(good);
    CHECK(opened > 100 && turned_down > 1000); /* a letter of a name changed is still a file; most else is none */
}

static void on_disk(void)
{
    static const float f[2] = {1.5f, -1};
    char err[400] = "";
    size_t len = 0;
    unsigned char *b = build("{\"w\":{\"dtype\":\"F32\",\"shape\":[2],\"data_offsets\":[0,8]}}", f, 8, &len);
    an_mapped m;
    an_st *s;
    float got[2];
    FILE *out = an_fopen("disk.safetensors", "wb");
    CHECK(out && b && fwrite(b, 1, len, out) == len);
    if (out) fclose(out);

    CHECK(an_map(&m, "disk.safetensors") == 0 && m.base && m.size == len && memcmp(m.base, b, len) == 0);
    an_unmap(&m);
    CHECK(m.base == NULL && m.size == 0);
    an_unmap(&m); /* twice does no harm */
    memset(&m, 1, sizeof(m));
    CHECK(an_map(&m, "not-there.safetensors") == -1 && m.base == NULL);
    CHECK(an_map(&m, NULL) == -1 && m.base == NULL);
    CHECK(an_map(&m, ".") == -1 && m.base == NULL); /* a folder: it opens on Linux and macOS, and is no file */
    CHECK(an_map(&m, "bad\xff.safetensors") == -1 && m.base == NULL);
    out = an_fopen("empty.safetensors", "wb");
    if (out) fclose(out);
    CHECK(an_map(&m, "empty.safetensors") == -1 && m.base == NULL);

    s = an_st_open("disk.safetensors", err, sizeof(err));
    CHECK(s && an_st_count(s) == 1 && an_st_floats(an_st_find(s, "w"), 0, 2, got) == 0 && got[0] == 1.5f && got[1] == -1);
    an_st_close(s);
    CHECK(an_st_open("not-there.safetensors", err, sizeof(err)) == NULL);
    CHECK(strcmp(err, "cannot read the weights not-there.safetensors: the file cannot be opened, or is empty") == 0);
    CHECK(an_st_open(".", err, sizeof(err)) == NULL && strstr(err, "cannot be opened, or is empty"));
    CHECK(an_st_open("empty.safetensors", err, sizeof(err)) == NULL && strstr(err, "cannot be opened, or is empty"));
    CHECK(an_st_open(NULL, err, sizeof(err)) == NULL);
    out = an_fopen("short.safetensors", "wb");
    CHECK(out && fwrite(b, 1, len - 1, out) == len - 1);
    if (out) fclose(out);
    CHECK(an_st_open("short.safetensors", err, sizeof(err)) == NULL);
    CHECK(strcmp(err, "cannot read the weights short.safetensors: not a safetensors file: \"w\" is said to lie outside the file") == 0);
    free(b);
}

int main(void)
{
    there_and_back();
    not_written();
    kinds();
    taken_as_they_are();
    refusals();
    damaged();
    on_disk();
    return t_report("safetensors");
}
