/* A weights file in the safetensors format (safetensors.h). */
#include "safetensors.h"

#include "files.h"
#include "mediatoros/json.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_TENSORS 1000000
#define MAX_NOTES 10000 /* each is held against those before it */
#define NOTES "__metadata__"
#define WHOLE_MAX 9007199254740991ll /* one below 2 to the 53rd: past it a number in JSON may have been rounded to its neighbour */

static const struct {
    const char *name;
    int type, bytes;
} KINDS[] = {
    {"F32", AN_ST_F32, 4}, {"F16", AN_ST_F16, 2}, {"BF16", AN_ST_BF16, 2}, {"F64", AN_ST_F64, 8}, {"I64", AN_ST_I64, 8},
    {"I32", AN_ST_I32, 4}, {"I16", AN_ST_I16, 2}, {"I8", AN_ST_I8, 1},     {"U64", AN_ST_U64, 8}, {"U32", AN_ST_U32, 4},
    {"U16", AN_ST_U16, 2}, {"U8", AN_ST_U8, 1},   {"BOOL", AN_ST_BOOL, 1},
};
#define N_KINDS ((int)(sizeof(KINDS) / sizeof(KINDS[0])))

struct an_st {
    an_mapped map;
    an_jdoc *doc;         /* the list of contents: names are its own */
    const an_json *notes; /* NULL when the file has none */
    an_st_tensor *tensors;
    int *by_name; /* the tensors' numbers, in the order of their names */
    int n;
};

static int fail(char *err, size_t errlen, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    if (err && errlen) vsnprintf(err, errlen, fmt, ap);
    va_end(ap);
    return -1;
}

static int little(void)
{
    static const uint16_t one = 1;
    return *(const unsigned char *)&one == 1;
}

/* ---------- reading ----------------------------------------------------- */

/* A tensor's place, for putting them in order. */
typedef struct {
    uint64_t begin, bytes;
    const char *name;
    int i;
} spot;

static int by_place(const void *a, const void *b)
{
    const spot *x = (const spot *)a, *y = (const spot *)b;
    if (x->begin != y->begin) return x->begin < y->begin ? -1 : 1;
    return x->bytes < y->bytes ? -1 : x->bytes > y->bytes; /* one of no size comes before one that starts where it does */
}

static int by_name(const void *a, const void *b) { return strcmp(((const spot *)a)->name, ((const spot *)b)->name); }

/* One entry of the list. begin is where its numbers start, counted from the
 * end of the list; room is how many bytes follow the list. */
static int entry(const char *name, const an_json *v, uint64_t room, an_st_tensor *t, uint64_t *begin, char *why, size_t max)
{
    const an_json *shape = an_json_get(v, "shape"), *place = an_json_get(v, "data_offsets"), *kind = an_json_get(v, "dtype");
    long long from = 0, to = 0, d = 0;
    int size = 0;
    if (!v || v->type != AN_J_OBJ || !kind || kind->type != AN_J_STR || !shape || shape->type != AN_J_ARR || !place || place->type != AN_J_ARR)
        return fail(why, max, "\"%.80s\" in its list lacks a kind, a shape or a place", name);
    if (shape->u.arr.n > AN_ST_DIMS) return fail(why, max, "\"%.80s\" has more than %d dimensions", name, AN_ST_DIMS);
    if (place->u.arr.n != 2 || !an_json_int(place->u.arr.items[0], 0, WHOLE_MAX, &from) || !an_json_int(place->u.arr.items[1], 0, WHOLE_MAX, &to) ||
        from > to || (uint64_t)to > room)
        return fail(why, max, "\"%.80s\" is said to lie outside the file", name);
    t->name = name;
    t->dims = (int)shape->u.arr.n;
    t->count = 1;
    for (int i = 0; i < t->dims; i++) {
        if (!an_json_int(shape->u.arr.items[i], 0, WHOLE_MAX, &d)) return fail(why, max, "\"%.80s\" has a shape that is no row of counts", name);
        if (d && t->count > UINT64_MAX / (uint64_t)d) return fail(why, max, "\"%.80s\" has a shape too large to count", name);
        t->shape[i] = (uint64_t)d;
        t->count *= (uint64_t)d;
    }
    t->type = AN_ST_OTHER;
    for (int i = 0; i < N_KINDS; i++)
        if (strcmp(kind->u.str.s, KINDS[i].name) == 0) t->type = KINDS[i].type, size = KINDS[i].bytes;
    t->bytes = (uint64_t)(to - from);
    if (size && (t->count > UINT64_MAX / (uint64_t)size || t->count * (uint64_t)size != t->bytes))
        return fail(why, max, "\"%.80s\" is not the size its shape says", name);
    *begin = (uint64_t)from;
    return 0;
}

static int contents(an_st *s, const an_json *root, const unsigned char *data, uint64_t room, spot *spots, char *why, size_t max)
{
    uint64_t at = 0;
    int seen = 0;
    for (size_t i = 0; i < root->u.obj.n; i++) {
        const an_json *v = root->u.obj.vals[i];
        if (strcmp(root->u.obj.keys[i], NOTES) == 0) { /* texts by name, each name once; or null for none, as the format's library takes it */
            int texts = !seen && v && (v->type == AN_J_NULL || (v->type == AN_J_OBJ && v->u.obj.n <= MAX_NOTES));
            for (size_t k = 0; texts && v->type == AN_J_OBJ && k < v->u.obj.n; k++) {
                texts = v->u.obj.vals[k] && v->u.obj.vals[k]->type == AN_J_STR;
                for (size_t j = 0; texts && j < k; j++) texts = strcmp(v->u.obj.keys[j], v->u.obj.keys[k]) != 0;
            }
            if (!texts) return fail(why, max, "its notes are there twice, or are not texts by name, each name once");
            if (v->type == AN_J_OBJ) s->notes = v;
            seen = 1;
            continue;
        }
        if (entry(root->u.obj.keys[i], v, room, &s->tensors[s->n], &spots[s->n].begin, why, max) != 0) return -1;
        s->tensors[s->n].data = s->tensors[s->n].type == AN_ST_OTHER ? NULL : data + spots[s->n].begin;
        spots[s->n].bytes = s->tensors[s->n].bytes, spots[s->n].name = s->tensors[s->n].name, spots[s->n].i = s->n;
        s->n++;
    }
    /* One after another, nothing between them and nothing after: room that
     * no tensor owns could carry anything. */
    qsort(spots, (size_t)s->n, sizeof(*spots), by_place);
    for (int i = 0; i < s->n; i++) {
        if (spots[i].begin != at) return fail(why, max, "\"%.80s\" overlaps another tensor, or room is left before it", spots[i].name);
        at += spots[i].bytes;
    }
    if (at != room) return fail(why, max, "%llu bytes at its end belong to no tensor", (unsigned long long)(room - at));
    qsort(spots, (size_t)s->n, sizeof(*spots), by_name);
    for (int i = 0; i < s->n; i++) {
        if (i && strcmp(spots[i - 1].name, spots[i].name) == 0) return fail(why, max, "\"%.80s\" is in its list twice", spots[i].name);
        s->by_name[i] = spots[i].i;
    }
    return 0;
}

static int parse(an_st *s, const unsigned char *base, uint64_t size, char *why, size_t max)
{
    char jerr[120] = "";
    const an_json *root;
    uint64_t head = 0;
    spot *spots;
    int rc;
    if (size < 8) return fail(why, max, "it is too short to be one");
    for (int i = 7; i >= 0; i--) head = head << 8 | base[i];
    if (head > size - 8) return fail(why, max, "its list of contents is said to be longer than the file");
    if (head > AN_JSON_MAX_BYTES) return fail(why, max, "its list of contents is larger than %u MB", AN_JSON_MAX_BYTES >> 20);
    if (head < 2 || base[8] != '{') return fail(why, max, "it does not begin as such a file does");
    s->doc = an_json_parse((const char *)base + 8, (size_t)head, jerr, sizeof(jerr));
    root = an_jdoc_root(s->doc);
    if (!root || root->type != AN_J_OBJ) return fail(why, max, "its list of contents cannot be read%s%s", jerr[0] ? ": " : "", jerr);
    if (root->u.obj.n > MAX_TENSORS) return fail(why, max, "it lists more than %d tensors", MAX_TENSORS);
    s->tensors = (an_st_tensor *)calloc(root->u.obj.n + 1, sizeof(*s->tensors));
    s->by_name = (int *)calloc(root->u.obj.n + 1, sizeof(int));
    spots = (spot *)calloc(root->u.obj.n + 1, sizeof(*spots));
    rc = s->tensors && s->by_name && spots ? contents(s, root, base + 8 + head, size - 8 - head, spots, why, max) : fail(why, max, "out of memory");
    free(spots);
    return rc;
}

an_st *an_st_read(const unsigned char *bytes, size_t len, char *err, size_t errlen)
{
    an_st *s = (an_st *)calloc(1, sizeof(*s));
    char why[200] = "";
    if (!s) {
        fail(err, errlen, "out of memory");
        return NULL;
    }
    if (!little()) an_strlcpy(why, "this kind of computer stores numbers the other way round", sizeof(why));
    else if (!bytes) an_strlcpy(why, "it is not there", sizeof(why));
    else if (parse(s, bytes, (uint64_t)len, why, sizeof(why)) == 0) return s;
    fail(err, errlen, "not a safetensors file: %s", why);
    an_st_close(s);
    return NULL;
}

an_st *an_st_open(const char *path, char *err, size_t errlen)
{
    an_mapped map;
    char why[240] = "";
    an_st *s;
    if (an_map(&map, path) != 0) {
        fail(err, errlen, "cannot read the weights %s: the file cannot be opened, or is empty", path ? path : "");
        return NULL;
    }
    s = an_st_read(map.base, (size_t)map.size, why, sizeof(why));
    if (!s) {
        an_unmap(&map);
        fail(err, errlen, "cannot read the weights %s: %s", path, why);
        return NULL;
    }
    s->map = map;
    return s;
}

void an_st_close(an_st *s)
{
    if (!s) return;
    an_unmap(&s->map);
    an_jdoc_free(s->doc);
    free(s->tensors);
    free(s->by_name);
    free(s);
}

int an_st_count(const an_st *s) { return s->n; }

const an_st_tensor *an_st_at(const an_st *s, int i) { return i >= 0 && i < s->n ? &s->tensors[i] : NULL; }

const an_st_tensor *an_st_find(const an_st *s, const char *name)
{
    int low = 0, high = s->n - 1;
    while (name && low <= high) {
        int mid = low + (high - low) / 2, c = strcmp(name, s->tensors[s->by_name[mid]].name);
        if (c == 0) return &s->tensors[s->by_name[mid]];
        if (c < 0) high = mid - 1;
        else low = mid + 1;
    }
    return NULL;
}

int an_st_note(const an_st *s, const char *key, char *out, size_t max)
{
    const an_json *v = s->notes && key ? an_json_get(s->notes, key) : NULL;
    if (!v || v->type != AN_J_STR || !out || !max) return -1;
    return an_strlcpy(out, v->u.str.s, max) == 0 ? 0 : -1;
}

static float half_to_float(uint16_t h)
{
    uint32_t sign = (uint32_t)(h & 0x8000u) << 16, exp = (h >> 10) & 31u, frac = h & 1023u, bits;
    float f;
    if (exp == 0) {
        if (frac == 0) bits = sign;
        else { /* smaller than the smallest of the usual form: shift until it is one */
            int shift = 0;
            while (!(frac & 1024u)) frac <<= 1, shift++;
            bits = sign | (uint32_t)(113 - shift) << 23 | (frac & 1023u) << 13;
        }
    } else if (exp == 31) bits = sign | 0x7f800000u | frac << 13;
    else bits = sign | (exp + 112u) << 23 | frac << 13;
    memcpy(&f, &bits, 4);
    return f;
}

int an_st_floats(const an_st_tensor *t, uint64_t from, uint64_t n, float *out)
{
    const unsigned char *p;
    if (!t || !t->data || from > t->count || n > t->count - from) return -1;
    switch (t->type) {
    case AN_ST_F32: memcpy(out, t->data + from * 4, (size_t)n * 4); return 0;
    case AN_ST_F16:
        p = t->data + from * 2;
        for (uint64_t i = 0; i < n; i++) out[i] = half_to_float((uint16_t)(p[i * 2] | p[i * 2 + 1] << 8));
        return 0;
    case AN_ST_BF16: /* the upper half of a float */
        p = t->data + from * 2;
        for (uint64_t i = 0; i < n; i++) {
            uint32_t bits = (uint32_t)p[i * 2] << 16 | (uint32_t)p[i * 2 + 1] << 24;
            memcpy(out + i, &bits, 4);
        }
        return 0;
    case AN_ST_F64:
        p = t->data + from * 8;
        for (uint64_t i = 0; i < n; i++) {
            double d;
            memcpy(&d, p + i * 8, 8);
            out[i] = (float)d;
        }
        return 0;
    default: return -1;
    }
}

/* ---------- writing ----------------------------------------------------- */

static int name_ok(const char *name) { return name && name[0] && an_utf8_valid_len(name, strlen(name)) == strlen(name); }

int an_st_write(const char *path, const an_st_text *notes, int n_notes, const an_st_out *t, int n, char *err, size_t errlen)
{
    an_sb head;
    unsigned char len[8];
    uint64_t at = 0;
    FILE *f;
    int bad = 0;
    if (!little()) return fail(err, errlen, "cannot write %s: this kind of computer stores numbers the other way round", path);
    for (int i = 0; i < n; i++) {
        if (!name_ok(t[i].name) || strcmp(t[i].name, NOTES) == 0 || t[i].dims < 0 || t[i].dims > AN_ST_DIMS)
            return fail(err, errlen, "cannot write %s: tensor %d has no name that can be written, or too many dimensions", path, i);
        for (int k = 0; k < i; k++)
            if (strcmp(t[k].name, t[i].name) == 0) return fail(err, errlen, "cannot write %s: \"%.80s\" is there twice", path, t[i].name);
    }
    for (int i = 0; i < n_notes; i++) {
        if (!name_ok(notes[i].key) || !notes[i].text || an_utf8_valid_len(notes[i].text, strlen(notes[i].text)) != strlen(notes[i].text))
            return fail(err, errlen, "cannot write %s: note %d is no text in UTF-8", path, i);
        for (int k = 0; k < i; k++)
            if (strcmp(notes[k].key, notes[i].key) == 0) return fail(err, errlen, "cannot write %s: the note \"%.80s\" is there twice", path, notes[i].key);
    }
    an_sb_init(&head);
    an_sb_puts(&head, "{\"" NOTES "\":{");
    for (int i = 0; i < n_notes; i++) {
        if (i) an_sb_puts(&head, ",");
        an_sb_json_str(&head, notes[i].key);
        an_sb_puts(&head, ":");
        an_sb_json_str(&head, notes[i].text);
    }
    an_sb_puts(&head, "}");
    for (int i = 0; i < n; i++) {
        uint64_t count = 1;
        an_sb_puts(&head, ",");
        an_sb_json_str(&head, t[i].name);
        an_sb_puts(&head, ":{\"dtype\":\"F32\",\"shape\":[");
        for (int k = 0; k < t[i].dims; k++) {
            an_sb_printf(&head, "%s%llu", k ? "," : "", (unsigned long long)t[i].shape[k]);
            count *= t[i].shape[k];
        }
        an_sb_printf(&head, "],\"data_offsets\":[%llu,%llu]}", (unsigned long long)at, (unsigned long long)(at + count * 4));
        at += count * 4;
    }
    an_sb_puts(&head, "}");
    while (head.len % 8) an_sb_puts(&head, " "); /* as the format's own library does: the numbers then lie evenly */
    if (head.oom) {
        an_sb_free(&head);
        return fail(err, errlen, "cannot write %s: out of memory", path);
    }
    for (int i = 0; i < 8; i++) len[i] = (unsigned char)((uint64_t)head.len >> (8 * i) & 255);
    f = an_fopen(path, "wb");
    if (!f) {
        an_sb_free(&head);
        return fail(err, errlen, "cannot write %s", path);
    }
    if (fwrite(len, 1, 8, f) != 8 || fwrite(head.buf, 1, head.len, f) != head.len) bad = 1;
    an_sb_free(&head);
    for (int i = 0; i < n && !bad; i++) {
        size_t bytes = 4;
        for (int k = 0; k < t[i].dims; k++) bytes *= (size_t)t[i].shape[k];
        if (bytes && fwrite(t[i].data, 1, bytes, f) != bytes) bad = 1;
    }
    if (an_sync(f) != 0) bad = 1;
    if (fclose(f) != 0) bad = 1;
    return bad ? fail(err, errlen, "cannot write %s: is the disk full?", path) : 0;
}
