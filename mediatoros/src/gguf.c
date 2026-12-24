#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#endif

#include "gguf.h"

#include "files.h"
#include "mediatoros/json.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

enum { T_U8, T_I8, T_U16, T_I16, T_U32, T_I32, T_F32, T_BOOL, T_STRING, T_ARRAY, T_U64, T_I64, T_F64, T_COUNT };
static const unsigned char SIZE_OF[T_COUNT] = {1, 1, 2, 2, 4, 4, 4, 1, 0, 0, 8, 8, 8};

#define MAX_TENSORS 1000000
#define MAX_NOTES 1000000
#define MAX_NAME 1024

typedef struct {
    const unsigned char *key, *value; /* in the file */
    uint64_t key_len;
    uint32_t type;
} note;

struct an_gguf {
    const unsigned char *base;
    uint64_t size;
    note *notes;
    uint64_t n_notes;
    an_gguf_tensor *tensors;
    char *names;
    uint64_t *offsets; /* of each matrix, from where the data starts */
    int n_tensors;
#if defined(_WIN32)
    HANDLE file, mapping;
#endif
};

static int fail(char *err, size_t errlen, const char *fmt, ...)
{
    va_list ap;
    va_start(ap, fmt);
    if (err && errlen) vsnprintf(err, errlen, fmt, ap);
    va_end(ap);
    return -1;
}

/* ---------- the file in memory ------------------------------------------ */

#if defined(_WIN32)
static int map_file(an_gguf *g, const char *path)
{
    WCHAR w[AN_FS_PATH_MAX];
    LARGE_INTEGER size;
    g->file = INVALID_HANDLE_VALUE;
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, w, AN_FS_PATH_MAX)) return -1;
    g->file = CreateFileW(w, GENERIC_READ, FILE_SHARE_READ, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (g->file == INVALID_HANDLE_VALUE || !GetFileSizeEx(g->file, &size) || size.QuadPart <= 0) return -1;
    g->mapping = CreateFileMappingW(g->file, NULL, PAGE_READONLY, 0, 0, NULL);
    if (!g->mapping) return -1;
    g->base = (const unsigned char *)MapViewOfFile(g->mapping, FILE_MAP_READ, 0, 0, 0);
    g->size = (uint64_t)size.QuadPart;
    return g->base ? 0 : -1;
}

static void unmap_file(an_gguf *g)
{
    if (g->base) UnmapViewOfFile(g->base);
    if (g->mapping) CloseHandle(g->mapping);
    if (g->file != INVALID_HANDLE_VALUE) CloseHandle(g->file);
}
#else
static int map_file(an_gguf *g, const char *path)
{
    struct stat st;
    int fd = open(path, O_RDONLY);
    if (fd < 0) return -1;
    if (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0 || (uint64_t)st.st_size > SIZE_MAX) {
        close(fd);
        return -1;
    }
    void *p = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return -1;
    g->base = (const unsigned char *)p;
    g->size = (uint64_t)st.st_size;
    return 0;
}

static void unmap_file(an_gguf *g)
{
    if (g->base) munmap((void *)g->base, (size_t)g->size);
}
#endif

/* ---------- reading ----------------------------------------------------- */

typedef struct {
    const unsigned char *base;
    uint64_t at, size;
    int bad;
} reader;

static const unsigned char *take(reader *r, uint64_t n)
{
    if (r->bad || n > r->size - r->at) {
        r->bad = 1;
        return NULL;
    }
    const unsigned char *p = r->base + r->at;
    r->at += n;
    return p;
}

static uint64_t take_u64(reader *r)
{
    const unsigned char *p = take(r, 8);
    uint64_t v = 0;
    for (int i = 7; p && i >= 0; i--) v = v << 8 | p[i];
    return v;
}

static uint32_t take_u32(reader *r)
{
    const unsigned char *p = take(r, 4);
    return p ? (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24 : 0;
}

static const unsigned char *take_string(reader *r, uint64_t *len)
{
    *len = take_u64(r);
    return take(r, *len);
}

/* Steps over a value of the given kind. */
static void skip_value(reader *r, uint32_t type, int depth)
{
    uint64_t len;
    if (type >= T_COUNT || depth > 4) r->bad = 1;
    else if (type == T_STRING) take_string(r, &len);
    else if (type == T_ARRAY) {
        uint32_t each = take_u32(r);
        uint64_t n = take_u64(r);
        if (each >= T_COUNT) r->bad = 1;
        else if (SIZE_OF[each]) {
            if (n > r->size) r->bad = 1; /* so that the product below cannot wrap */
            else take(r, n * SIZE_OF[each]);
        } else
            for (uint64_t i = 0; i < n && !r->bad; i++) skip_value(r, each, depth + 1);
    } else take(r, SIZE_OF[type]);
}

/* Bytes that one group of a kind takes; the sizes are those of ggml's blocks. */
static size_t group_bytes(uint32_t type)
{
    switch (type) {
    case AN_GGUF_F32: return 4;
    case AN_GGUF_F16:
    case AN_GGUF_BF16: return 2;
    case AN_GGUF_Q4_0: return 18;
    case AN_GGUF_Q4_1: return 20;
    case AN_GGUF_Q5_0: return 22;
    case AN_GGUF_Q5_1: return 24;
    case AN_GGUF_Q8_0: return 34;
    case AN_GGUF_Q2_K: return 84;
    case AN_GGUF_Q3_K: return 110;
    case AN_GGUF_Q4_K: return 144;
    case AN_GGUF_Q5_K: return 176;
    case AN_GGUF_Q6_K: return 210;
    default: return 0;
    }
}

int an_gguf_group(uint32_t type)
{
    switch (type) {
    case AN_GGUF_F32:
    case AN_GGUF_F16:
    case AN_GGUF_BF16: return 1;
    case AN_GGUF_Q4_0:
    case AN_GGUF_Q4_1:
    case AN_GGUF_Q5_0:
    case AN_GGUF_Q5_1:
    case AN_GGUF_Q8_0: return 32;
    case AN_GGUF_Q2_K:
    case AN_GGUF_Q3_K:
    case AN_GGUF_Q4_K:
    case AN_GGUF_Q5_K:
    case AN_GGUF_Q6_K: return 256;
    default: return 0;
    }
}

size_t an_gguf_row_bytes(uint32_t type, uint64_t n)
{
    uint64_t group = (uint64_t)an_gguf_group(type);
    if (!group || n == 0 || n > (1u << 30) || n % group) return 0;
    return (size_t)(n / group) * group_bytes(type);
}

static int parse(an_gguf *g, char *err, size_t errlen)
{
    reader r = {g->base, 0, g->size, 0};
    const unsigned char *magic = take(&r, 4);
    if (!magic || memcmp(magic, "GGUF", 4) != 0) return fail(err, errlen, "it is not a GGUF file");
    uint32_t version = take_u32(&r);
    if (version != 2 && version != 3) return fail(err, errlen, "it is GGUF version %u, and only 2 and 3 are known", (unsigned)version);
    uint64_t n_tensors = take_u64(&r), n_notes = take_u64(&r), align = 32, names_len = 0;
    if (r.bad || n_tensors > MAX_TENSORS || n_notes > MAX_NOTES) return fail(err, errlen, "its start makes no sense");
    g->notes = (note *)calloc((size_t)n_notes + 1, sizeof(note));
    g->tensors = (an_gguf_tensor *)calloc((size_t)n_tensors + 1, sizeof(an_gguf_tensor));
    if (!g->notes || !g->tensors) return fail(err, errlen, "out of memory");
    for (uint64_t i = 0; i < n_notes; i++) {
        note *k = &g->notes[i];
        k->key = take_string(&r, &k->key_len);
        k->type = take_u32(&r);
        k->value = g->base + r.at;
        skip_value(&r, k->type, 0);
        if (r.bad) return fail(err, errlen, "its notes run past its end");
        g->n_notes = i + 1;
    }
    double a;
    if (an_gguf_number(g, "general.alignment", &a) == 0) {
        if (!(a >= 1 && a <= 65536) || ((uint64_t)a & ((uint64_t)a - 1))) return fail(err, errlen, "its alignment makes no sense");
        align = (uint64_t)a;
    }
    /* the list of matrices: once for the room their names need, once to keep them */
    uint64_t list = r.at;
    for (int pass = 0; pass < 2; pass++) {
        char *name = g->names;
        r.at = list;
        for (uint64_t i = 0; i < n_tensors; i++) {
            an_gguf_tensor *t = &g->tensors[i];
            uint64_t len, offset;
            const unsigned char *s = take_string(&r, &len);
            uint32_t n_dims = take_u32(&r);
            if (r.bad || len == 0 || len > MAX_NAME || memchr(s, 0, (size_t)len) || n_dims < 1 || n_dims > 4)
                return fail(err, errlen, "its list of matrices makes no sense");
            uint64_t dim[4] = {1, 1, 1, 1}, rows = 1;
            for (uint32_t d = 0; d < n_dims; d++) {
                dim[d] = take_u64(&r);
                if (dim[d] == 0 || dim[d] > (1u << 30)) r.bad = 1;
                else if (d > 0) {
                    if (rows > (UINT64_MAX >> 31)) r.bad = 1;
                    rows *= dim[d];
                }
            }
            uint32_t type = take_u32(&r);
            offset = take_u64(&r);
            if (r.bad) return fail(err, errlen, "its list of matrices makes no sense");
            if (pass == 0) {
                names_len += len + 1;
                continue;
            }
            memcpy(name, s, (size_t)len);
            name[len] = '\0';
            t->name = name;
            name += len + 1;
            /* a file may count dimensions of one at the end, and llama.cpp's own tool for
             * storing a model another way does: a matrix is still a matrix */
            while (n_dims > 1 && dim[n_dims - 1] == 1) n_dims--;
            t->n_dims = (int)n_dims;
            memcpy(t->dim, dim, sizeof(dim));
            t->type = type;
            size_t row = an_gguf_row_bytes(type, dim[0]);
            if (row && rows > UINT64_MAX / row) return fail(err, errlen, "its matrix %s is too large", t->name);
            if (offset % align) return fail(err, errlen, "its matrix %s is not where one may be", t->name);
            t->bytes = row ? rows * row : 0;
            g->offsets[i] = offset;
            g->n_tensors = (int)i + 1;
        }
        if (pass == 0) {
            g->names = (char *)malloc((size_t)names_len + 1);
            g->offsets = (uint64_t *)calloc((size_t)n_tensors + 1, sizeof(uint64_t));
            if (!g->names || !g->offsets) return fail(err, errlen, "out of memory");
        }
    }
    uint64_t start = r.at + (align - r.at % align) % align;
    if (start > g->size) return fail(err, errlen, "it ends before its data starts");
    for (int i = 0; i < g->n_tensors; i++) {
        an_gguf_tensor *t = &g->tensors[i];
        if (!t->bytes) continue; /* of a kind this program does not compute with */
        if (g->offsets[i] > g->size - start || t->bytes > g->size - start - g->offsets[i])
            return fail(err, errlen, "its matrix %s runs past its end: the file is cut short or damaged", t->name);
        t->data = g->base + start + g->offsets[i];
    }
    return 0;
}

an_gguf *an_gguf_open(const char *path, char *err, size_t errlen)
{
    static const uint16_t one = 1;
    an_gguf *g = (an_gguf *)calloc(1, sizeof(*g));
    char why[200] = "";
    if (!g) {
        fail(err, errlen, "out of memory");
        return NULL;
    }
    if (*(const unsigned char *)&one != 1) an_strlcpy(why, "this kind of computer stores numbers the other way round", sizeof(why));
    else if (!path || map_file(g, path) != 0) an_strlcpy(why, "it cannot be opened, or is empty", sizeof(why));
    else if (parse(g, why, sizeof(why)) == 0) return g;
    fail(err, errlen, "cannot read the model %s: %s", path ? path : "", why);
    an_gguf_close(g);
    return NULL;
}

void an_gguf_close(an_gguf *g)
{
    if (!g) return;
    unmap_file(g);
    free(g->notes);
    free(g->tensors);
    free(g->names);
    free(g->offsets);
    free(g);
}

int an_gguf_count(const an_gguf *g) { return g->n_tensors; }
const an_gguf_tensor *an_gguf_at(const an_gguf *g, int i) { return i >= 0 && i < g->n_tensors ? &g->tensors[i] : NULL; }

const an_gguf_tensor *an_gguf_find(const an_gguf *g, const char *name)
{
    for (int i = 0; i < g->n_tensors; i++)
        if (strcmp(g->tensors[i].name, name) == 0) return &g->tensors[i];
    return NULL;
}

static const note *find_note(const an_gguf *g, const char *key)
{
    size_t len = strlen(key);
    for (uint64_t i = 0; i < g->n_notes; i++)
        if (g->notes[i].key_len == len && memcmp(g->notes[i].key, key, len) == 0) return &g->notes[i];
    return NULL;
}

int an_gguf_text(const an_gguf *g, const char *key, char *out, size_t max)
{
    const note *k = find_note(g, key);
    uint64_t len = 0;
    if (!k || k->type != T_STRING || max == 0) return -1;
    for (int i = 7; i >= 0; i--) len = len << 8 | k->value[i];
    if (len >= max || memchr(k->value + 8, 0, (size_t)len)) return -1;
    memcpy(out, k->value + 8, (size_t)len);
    out[len] = '\0';
    return 0;
}

int an_gguf_has(const an_gguf *g, const char *key) { return find_note(g, key) != NULL; }

int an_gguf_note_name(const an_gguf *g, uint64_t i, char *out, size_t max)
{
    if (!out || max == 0) return 1;
    out[0] = '\0';
    if (!g || i >= g->n_notes) return 1;
    size_t len = g->notes[i].key_len, take = len < max ? len : max - 1;
    memcpy(out, g->notes[i].key, take);
    out[take] = '\0';
    return take < len ? -1 : 0;
}

int an_gguf_number(const an_gguf *g, const char *key, double *out)
{
    const note *k = find_note(g, key);
    const unsigned char *p = k ? k->value : NULL;
    if (!k || k->type >= T_COUNT || !SIZE_OF[k->type]) return -1;
    switch (k->type) {
    case T_U8:
    case T_BOOL: *out = p[0]; break;
    case T_I8: *out = (int8_t)p[0]; break;
    case T_U16: { uint16_t v; memcpy(&v, p, 2); *out = v; break; }
    case T_I16: { int16_t v; memcpy(&v, p, 2); *out = v; break; }
    case T_U32: { uint32_t v; memcpy(&v, p, 4); *out = v; break; }
    case T_I32: { int32_t v; memcpy(&v, p, 4); *out = v; break; }
    case T_F32: { float v; memcpy(&v, p, 4); *out = v; break; }
    case T_U64: { uint64_t v; memcpy(&v, p, 8); *out = (double)v; break; }
    case T_I64: { int64_t v; memcpy(&v, p, 8); *out = (double)v; break; }
    default: { double v; memcpy(&v, p, 8); *out = v; break; }
    }
    return 0;
}

/* ---------- writing ----------------------------------------------------- */

typedef struct {
    FILE *f;
    uint64_t at;
    int bad;
} writer;

static void put(writer *w, const void *p, size_t n)
{
    if (n && fwrite(p, 1, n, w->f) != n) w->bad = 1;
    w->at += n;
}

static void put_u32(writer *w, uint32_t v) { put(w, &v, 4); }
static void put_u64(writer *w, uint64_t v) { put(w, &v, 8); }

static void put_string(writer *w, const char *s)
{
    put_u64(w, strlen(s));
    put(w, s, strlen(s));
}

static void put_text_note(writer *w, const char *key, const char *value)
{
    put_string(w, key);
    put_u32(w, T_STRING);
    put_string(w, value);
}

static void pad(writer *w)
{
    static const char zeros[32];
    put(w, zeros, (size_t)((32 - w->at % 32) % 32));
}

int an_gguf_write(const char *path, const an_gguf_note *notes, int n_notes, const an_gguf_out *t, int n, char *err, size_t errlen)
{
    writer w = {an_fopen(path, "wb"), 0, 0};
    uint64_t offset = 0;
    if (!w.f) return fail(err, errlen, "cannot write %s", path);
    put(&w, "GGUF", 4);
    put_u32(&w, 3);
    put_u64(&w, (uint64_t)n);
    put_u64(&w, (uint64_t)n_notes);
    for (int i = 0; i < n_notes; i++) {
        if (notes[i].text) {
            put_text_note(&w, notes[i].key, notes[i].text);
            continue;
        }
        put_string(&w, notes[i].key);
        put_u32(&w, notes[i].whole ? T_U32 : T_F32);
        if (notes[i].whole) put_u32(&w, (uint32_t)notes[i].number);
        else {
            float v = (float)notes[i].number;
            put(&w, &v, 4);
        }
    }
    for (int i = 0; i < n; i++) {
        put_string(&w, t[i].name);
        put_u32(&w, 2);
        put_u64(&w, t[i].dim[0]);
        put_u64(&w, t[i].dim[1]);
        put_u32(&w, AN_GGUF_F32);
        put_u64(&w, offset);
        offset += t[i].dim[0] * t[i].dim[1] * 4;
        offset += (32 - offset % 32) % 32;
    }
    pad(&w);
    for (int i = 0; i < n; i++) {
        put(&w, t[i].data, (size_t)(t[i].dim[0] * t[i].dim[1] * 4));
        pad(&w);
    }
    if (an_sync(w.f) != 0) w.bad = 1; /* it takes the place of the one kept before */
    if (fclose(w.f) != 0) w.bad = 1;
    return w.bad ? fail(err, errlen, "cannot write %s: is the disk full?", path) : 0;
}

int an_gguf_write_adapter(const char *path, const char *arch, float alpha, const an_gguf_out *t, int n, char *err, size_t errlen)
{
    const an_gguf_note notes[5] = {
        {"general.architecture", arch, 0, 0}, {"general.type", "adapter", 0, 0}, {"general.name", "LoRA Adapter", 0, 0},
        {"adapter.type", "lora", 0, 0},       {"adapter.lora.alpha", NULL, alpha, 0},
    };
    return an_gguf_write(path, notes, 5, t, n, err, errlen);
}
