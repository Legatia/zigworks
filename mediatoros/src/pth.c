/* A weights file as PyTorch writes it, read without PyTorch. See pth.h.
 *
 * The layout was taken from what such files hold (torch.save since 1.6: a
 * zip written without packing, "NAME/data.pkl" and "NAME/data/0", "/1", ...),
 * and the instructions from Python's own description of pickles
 * (pickletools). Every length is checked against what is there: the file is
 * someone else's. */
#include "pth.h"

#include "files.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void *fail(char *err, size_t errlen, const char *msg)
{
    if (err && errlen) snprintf(err, errlen, "%s", msg);
    return NULL;
}

static unsigned rd16(const unsigned char *p) { return (unsigned)p[0] | (unsigned)p[1] << 8; }
static unsigned long long rd32(const unsigned char *p) { return (unsigned long long)rd16(p) | (unsigned long long)rd16(p + 2) << 16; }
static unsigned long long rd64(const unsigned char *p) { return rd32(p) | rd32(p + 4) << 32; }

/* ---------- the zip ----------------------------------------------------- */

typedef struct {
    const unsigned char *name;
    size_t name_len;
    unsigned method;             /* 0: not packed */
    unsigned long long at, size; /* where its bytes are, and how many */
} zentry;

typedef struct {
    const unsigned char *b;
    size_t len;
    zentry *e;
    size_t n;
} zip;

static int zip_open(zip *z, const unsigned char *b, size_t len)
{
    size_t at, least;
    unsigned long long count, cd_size, cd_at;
    const unsigned char *p, *end;
    z->b = b, z->len = len, z->e = NULL, z->n = 0;
    /* the record at the very end: 22 bytes, and a comment of up to 65535 after it */
    if (len < 22) return -1;
    at = len - 22;
    least = len > 22 + 65535 ? len - 22 - 65535 : 0;
    while (rd32(b + at) != 0x06054b50) {
        if (at == least) return -1;
        at--;
    }
    count = rd16(b + at + 10), cd_size = rd32(b + at + 12), cd_at = rd32(b + at + 16);
    if (count == 0xFFFF || cd_size == 0xFFFFFFFF || cd_at == 0xFFFFFFFF) {
        /* too large for that record: a larger one, found by a pointer just before */
        unsigned long long big;
        if (at < 20 || rd32(b + at - 20) != 0x07064b50) return -1;
        big = rd64(b + at - 20 + 8);
        if (big > len || len - big < 56 || rd32(b + big) != 0x06064b50) return -1;
        count = rd64(b + big + 32), cd_size = rd64(b + big + 40), cd_at = rd64(b + big + 48);
    }
    if (cd_at > len || cd_size > len - cd_at || count > 1000000 || count > cd_size / 46) return -1;
    z->e = (zentry *)calloc(count ? (size_t)count : 1, sizeof(zentry));
    if (!z->e) return -1;
    p = b + cd_at, end = p + cd_size;
    for (size_t i = 0; i < count; i++) {
        unsigned n, x, c;
        unsigned long long packed, size, local, data;
        const unsigned char *q, *qe;
        zentry *e = &z->e[i];
        if (end - p < 46 || rd32(p) != 0x02014b50) return -1;
        n = rd16(p + 28), x = rd16(p + 30), c = rd16(p + 32);
        if ((size_t)(end - p) < 46 + (size_t)n + x + c) return -1;
        packed = rd32(p + 20), size = rd32(p + 24), local = rd32(p + 42);
        /* numbers that do not fit in four bytes stand in an extra field, in this order */
        for (q = p + 46 + n, qe = q + x; qe - q >= 4; q += 4 + rd16(q + 2)) {
            unsigned l = rd16(q + 2);
            const unsigned char *v = q + 4;
            if ((size_t)(qe - q - 4) < l) return -1;
            if (rd16(q) != 1) continue;
            if (size == 0xFFFFFFFF) {
                if (l < 8) return -1;
                size = rd64(v), v += 8, l -= 8;
            }
            if (packed == 0xFFFFFFFF) {
                if (l < 8) return -1;
                packed = rd64(v), v += 8, l -= 8;
            }
            if (local == 0xFFFFFFFF) {
                if (l < 8) return -1;
                local = rd64(v);
            }
        }
        /* its bytes come after a header of its own, whose length only that header says */
        if (local > len || len - local < 30 || rd32(b + local) != 0x04034b50) return -1;
        data = local + 30 + rd16(b + local + 26) + rd16(b + local + 28);
        if (data > len || packed > len - data) return -1;
        e->name = p + 46, e->name_len = n, e->method = rd16(p + 10);
        e->at = data, e->size = e->method == 0 ? size : packed;
        if (e->method == 0 && size != packed) return -1;
        z->n = i + 1;
        p += 46 + (size_t)n + x + c;
    }
    return 0;
}

static const zentry *zip_find(const zip *z, const char *name, size_t len)
{
    for (size_t i = 0; i < z->n; i++)
        if (z->e[i].name_len == len && memcmp(z->e[i].name, name, len) == 0) return &z->e[i];
    return NULL;
}

/* ---------- the pickle -------------------------------------------------- */

enum { V_NONE, V_BOOL, V_INT, V_FLOAT, V_STR, V_TUPLE, V_LIST, V_DICT, V_GLOBAL, V_STORAGE, V_TENSOR, V_MARK };
enum { G_DICT = 1, G_TENSOR, G_PARAMETER, G_FLOATS, G_OTHER_NUMBERS };

typedef struct {
    unsigned char kind;
    int n, cap;             /* of items */
    int *items;             /* a tuple's or a list's values; a dict's keys and values in turn */
    long long i;            /* a whole number; which global; a storage's count; a tensor's offset */
    const unsigned char *s; /* a text; a storage's name */
    size_t len;
    int ref;                /* a tensor's storage; a storage's kind */
    int dims;               /* a tensor's, or -1 for one this reader cannot hand out */
    long long shape[AN_PTH_DIMS];
} value;

#define MOST_VALUES 1000000
#define MOST_MEMO (1 << 22)

typedef struct {
    const unsigned char *b;
    size_t len, at;
    value *v;
    int nv, capv;
    int *stack;
    int ns, caps;
    int *memo;
    int nm, next_memo;
    char why[200];
} vm;

static int bad(vm *m, const char *why)
{
    if (!m->why[0]) snprintf(m->why, sizeof(m->why), "%s", why);
    return -1;
}

static int new_value(vm *m, int kind)
{
    if (m->nv == m->capv) {
        int cap = m->capv ? m->capv * 2 : 1024;
        value *v;
        if (m->nv >= MOST_VALUES) return bad(m, "the weights file is too large for this reader");
        v = (value *)realloc(m->v, (size_t)cap * sizeof(value));
        if (!v) return bad(m, "out of memory");
        m->v = v, m->capv = cap;
    }
    memset(&m->v[m->nv], 0, sizeof(value));
    m->v[m->nv].kind = (unsigned char)kind;
    return m->nv++;
}

static int push(vm *m, int v)
{
    if (v < 0) return -1;
    if (m->ns == m->caps) {
        int cap = m->caps ? m->caps * 2 : 256;
        int *s = (int *)realloc(m->stack, (size_t)cap * sizeof(int));
        if (!s) return bad(m, "out of memory");
        m->stack = s, m->caps = cap;
    }
    m->stack[m->ns++] = v;
    return 0;
}

/* The value on top, taken off: never a mark. */
static int pop(vm *m)
{
    if (m->ns < 1 || m->v[m->stack[m->ns - 1]].kind == V_MARK) return bad(m, "the weights file is not a pickle this reader can follow");
    return m->stack[--m->ns];
}

static int top(vm *m)
{
    if (m->ns < 1 || m->v[m->stack[m->ns - 1]].kind == V_MARK) return bad(m, "the weights file is not a pickle this reader can follow");
    return m->stack[m->ns - 1];
}

static int add_item(vm *m, int to, int item)
{
    value *c = &m->v[to];
    if (c->n == c->cap) {
        int cap = c->cap ? c->cap * 2 : 4;
        int *it = (int *)realloc(c->items, (size_t)cap * sizeof(int));
        if (!it) return bad(m, "out of memory");
        c->items = it, c->cap = cap;
    }
    c->items[c->n++] = item;
    return 0;
}

/* What lies above the topmost mark goes into `to`, and the mark with it. */
static int to_mark(vm *m, int to)
{
    int at = m->ns - 1;
    while (at >= 0 && m->v[m->stack[at]].kind != V_MARK) at--;
    if (at < 0) return bad(m, "the weights file is not a pickle this reader can follow");
    for (int i = at + 1; i < m->ns; i++)
        if (add_item(m, to, m->stack[i]) != 0) return -1;
    m->ns = at;
    return 0;
}

static int need(vm *m, size_t n)
{
    return m->len - m->at >= n ? 0 : bad(m, "the weights file ends in the middle of its pickle");
}

static int memo_put(vm *m, long long at)
{
    int v = top(m);
    if (v < 0) return -1;
    if (at < 0 || at >= MOST_MEMO) return bad(m, "the weights file is too large for this reader");
    if (at >= m->nm) {
        int n = m->nm ? m->nm : 256;
        int *mm;
        while (n <= at) n *= 2;
        mm = (int *)realloc(m->memo, (size_t)n * sizeof(int));
        if (!mm) return bad(m, "out of memory");
        for (int i = m->nm; i < n; i++) mm[i] = -1;
        m->memo = mm, m->nm = n;
    }
    m->memo[at] = v;
    return 0;
}

static int memo_get(vm *m, long long at)
{
    if (at < 0 || at >= m->nm || m->memo[at] < 0) return bad(m, "the weights file is not a pickle this reader can follow");
    return push(m, m->memo[at]);
}

static int is_text(const value *v, const char *s) { return v->kind == V_STR && v->len == strlen(s) && memcmp(v->s, s, v->len) == 0; }

static int push_text(vm *m, size_t n)
{
    int v;
    if (need(m, n) != 0 || (v = new_value(m, V_STR)) < 0) return -1;
    m->v[v].s = m->b + m->at, m->v[v].len = n;
    m->at += n;
    return push(m, v);
}

static int push_int(vm *m, long long i, int kind)
{
    int v = new_value(m, kind);
    if (v < 0) return -1;
    m->v[v].i = i;
    return push(m, v);
}

/* A name a pickle may call on: one of the few a weights file needs. */
static int global(vm *m, const unsigned char *mod, size_t mod_len, const unsigned char *name, size_t name_len)
{
    static const char *const OTHERS[] = {"DoubleStorage", "HalfStorage", "LongStorage", "IntStorage", "ShortStorage",
                                         "CharStorage", "ByteStorage", "BoolStorage", "BFloat16Storage"};
#define IS(s, l, lit) ((l) == sizeof(lit) - 1 && memcmp((s), lit, (l)) == 0)
    int which = 0, v;
    if (IS(mod, mod_len, "collections") && IS(name, name_len, "OrderedDict")) which = G_DICT;
    else if (IS(mod, mod_len, "torch._utils") && IS(name, name_len, "_rebuild_tensor_v2")) which = G_TENSOR;
    else if (IS(mod, mod_len, "torch._utils") && IS(name, name_len, "_rebuild_parameter")) which = G_PARAMETER;
    else if (IS(mod, mod_len, "torch") && IS(name, name_len, "FloatStorage")) which = G_FLOATS;
    else if (IS(mod, mod_len, "torch"))
        for (size_t i = 0; i < sizeof(OTHERS) / sizeof(OTHERS[0]); i++)
            if (name_len == strlen(OTHERS[i]) && memcmp(name, OTHERS[i], name_len) == 0) which = G_OTHER_NUMBERS;
#undef IS
    if (!which) {
        char shown[120];
        size_t k = 0;
        for (size_t i = 0; i < mod_len + 1 + name_len && k + 1 < sizeof(shown); i++) {
            unsigned char ch = i < mod_len ? mod[i] : i == mod_len ? '.' : name[i - mod_len - 1];
            shown[k++] = ch >= 0x20 && ch < 0x7f ? (char)ch : '?';
        }
        shown[k] = '\0';
        snprintf(m->why, sizeof(m->why), "the weights file names %s, which this reader does not take", shown);
        return -1;
    }
    if ((v = new_value(m, V_GLOBAL)) < 0) return -1;
    m->v[v].i = which;
    return push(m, v);
}

/* A call: the three things such a file may make. */
static int reduce(vm *m)
{
    int args = pop(m), fn = args < 0 ? -1 : pop(m), v;
    const value *a;
    if (fn < 0) return -1;
    a = &m->v[args];
    if (m->v[fn].kind != V_GLOBAL || a->kind != V_TUPLE) return bad(m, "the weights file is not a pickle this reader can follow");
    switch ((int)m->v[fn].i) {
    case G_DICT:
        if (a->n != 0) return bad(m, "the weights file is not a pickle this reader can follow");
        return push(m, new_value(m, V_DICT));
    case G_PARAMETER:
        if (a->n < 1) return bad(m, "the weights file is not a pickle this reader can follow");
        return push(m, a->items[0]);
    case G_TENSOR: {
        const value *st, *size, *stride;
        long long step = 1;
        if (a->n < 4) return bad(m, "the weights file is not a pickle this reader can follow");
        st = &m->v[a->items[0]], size = &m->v[a->items[2]], stride = &m->v[a->items[3]];
        if (st->kind != V_STORAGE || m->v[a->items[1]].kind != V_INT || size->kind != V_TUPLE || stride->kind != V_TUPLE || size->n != stride->n)
            return bad(m, "the weights file is not a pickle this reader can follow");
        if ((v = new_value(m, V_TENSOR)) < 0) return -1;
        a = &m->v[args], size = &m->v[a->items[2]], stride = &m->v[a->items[3]]; /* new_value may have moved them */
        m->v[v].ref = a->items[0];
        m->v[v].i = m->v[a->items[1]].i;
        m->v[v].dims = size->n <= AN_PTH_DIMS ? size->n : -1;
        for (int d = size->n - 1; d >= 0 && m->v[v].dims >= 0; d--) {
            const value *sz = &m->v[size->items[d]], *sd = &m->v[stride->items[d]];
            if (sz->kind != V_INT || sd->kind != V_INT || sz->i < 0 || sz->i > 0x7fffffff) return bad(m, "the weights file is not a pickle this reader can follow");
            /* laid out row after row, or not for this reader */
            if (sd->i != step && sz->i > 1) m->v[v].dims = -1;
            else m->v[v].shape[d] = sz->i;
            if (sz->i && step > ((long long)1 << 40) / sz->i) return bad(m, "the weights file is not a pickle this reader can follow");
            step *= sz->i;
        }
        return push(m, v);
    }
    default: return bad(m, "the weights file is not a pickle this reader can follow");
    }
}

/* ("storage", its kind, its name, where it was, how many numbers) */
static int storage(vm *m)
{
    int pid = pop(m), v;
    const value *t;
    if (pid < 0) return -1;
    t = &m->v[pid];
    if (t->kind != V_TUPLE || t->n < 5 || !is_text(&m->v[t->items[0]], "storage") || m->v[t->items[1]].kind != V_GLOBAL ||
        (m->v[t->items[1]].i != G_FLOATS && m->v[t->items[1]].i != G_OTHER_NUMBERS) || m->v[t->items[2]].kind != V_STR ||
        m->v[t->items[4]].kind != V_INT || m->v[t->items[4]].i < 0)
        return bad(m, "the weights file has a part this reader does not know");
    if ((v = new_value(m, V_STORAGE)) < 0) return -1;
    t = &m->v[pid];
    m->v[v].ref = (int)m->v[t->items[1]].i;
    m->v[v].s = m->v[t->items[2]].s, m->v[v].len = m->v[t->items[2]].len;
    m->v[v].i = m->v[t->items[4]].i;
    return push(m, v);
}

/* Follows the pickle to its end. Returns what it made, or -1 with m->why. */
static int run(vm *m)
{
    for (;;) {
        unsigned op;
        int a, b2, c;
        if (need(m, 1) != 0) return -1;
        op = m->b[m->at++];
        switch (op) {
        case 0x80: /* which version of pickles */
            if (need(m, 1) != 0) return -1;
            if (m->b[m->at] < 2 || m->b[m->at] > 5) return bad(m, "the weights file is a pickle of a version this reader does not know");
            m->at++;
            break;
        case 0x95: /* a frame: only a length */
            if (need(m, 8) != 0) return -1;
            m->at += 8;
            break;
        case '.': return top(m);
        case '(':
            if (push(m, new_value(m, V_MARK)) != 0) return -1;
            break;
        case '}':
            if (push(m, new_value(m, V_DICT)) != 0) return -1;
            break;
        case ']':
            if (push(m, new_value(m, V_LIST)) != 0) return -1;
            break;
        case ')':
            if (push(m, new_value(m, V_TUPLE)) != 0) return -1;
            break;
        case 'N':
            if (push(m, new_value(m, V_NONE)) != 0) return -1;
            break;
        case 0x88:
        case 0x89:
            if (push_int(m, op == 0x88, V_BOOL) != 0) return -1;
            break;
        case 'q':
            if (need(m, 1) != 0 || memo_put(m, m->b[m->at]) != 0) return -1;
            m->at += 1;
            break;
        case 'r':
            if (need(m, 4) != 0 || memo_put(m, (long long)rd32(m->b + m->at)) != 0) return -1;
            m->at += 4;
            break;
        case 0x94:
            if (memo_put(m, m->next_memo) != 0) return -1;
            m->next_memo++;
            break;
        case 'h':
            if (need(m, 1) != 0 || memo_get(m, m->b[m->at]) != 0) return -1;
            m->at += 1;
            break;
        case 'j':
            if (need(m, 4) != 0 || memo_get(m, (long long)rd32(m->b + m->at)) != 0) return -1;
            m->at += 4;
            break;
        case 'X': {
            unsigned long long n;
            if (need(m, 4) != 0) return -1;
            n = rd32(m->b + m->at), m->at += 4;
            if (push_text(m, (size_t)n) != 0) return -1;
            break;
        }
        case 0x8c: {
            size_t n;
            if (need(m, 1) != 0) return -1;
            n = m->b[m->at++];
            if (push_text(m, n) != 0) return -1;
            break;
        }
        case 'K':
            if (need(m, 1) != 0 || push_int(m, m->b[m->at], V_INT) != 0) return -1;
            m->at += 1;
            break;
        case 'M':
            if (need(m, 2) != 0 || push_int(m, rd16(m->b + m->at), V_INT) != 0) return -1;
            m->at += 2;
            break;
        case 'J':
            if (need(m, 4) != 0 || push_int(m, (int32_t)(uint32_t)rd32(m->b + m->at), V_INT) != 0) return -1;
            m->at += 4;
            break;
        case 0x8a: { /* a whole number of up to eight bytes */
            unsigned n;
            uint64_t u = 0;
            if (need(m, 1) != 0) return -1;
            n = m->b[m->at++];
            if (n > 8) return bad(m, "the weights file has a number too large for this reader");
            if (need(m, n) != 0) return -1;
            for (unsigned i = 0; i < n; i++) u |= (uint64_t)m->b[m->at + i] << (8 * i);
            if (n && n < 8 && (m->b[m->at + n - 1] & 0x80)) u |= ~(uint64_t)0 << (8 * n);
            m->at += n;
            if (push_int(m, (long long)(int64_t)u, V_INT) != 0) return -1;
            break;
        }
        case 'G': /* a number with a point: kept only as being one */
            if (need(m, 8) != 0 || push(m, new_value(m, V_FLOAT)) != 0) return -1;
            m->at += 8;
            break;
        case 't':
            if ((a = new_value(m, V_TUPLE)) < 0 || to_mark(m, a) != 0 || push(m, a) != 0) return -1;
            break;
        case 0x85:
        case 0x86:
        case 0x87: {
            int n = (int)op - 0x84, got[3];
            for (int i = n - 1; i >= 0; i--)
                if ((got[i] = pop(m)) < 0) return -1;
            if ((a = new_value(m, V_TUPLE)) < 0) return -1;
            for (int i = 0; i < n; i++)
                if (add_item(m, a, got[i]) != 0) return -1;
            if (push(m, a) != 0) return -1;
            break;
        }
        case 'c': { /* a name: its module and itself, a line each */
            size_t s0 = m->at, s1, e1;
            while (m->at < m->len && m->b[m->at] != '\n') m->at++;
            s1 = m->at + 1;
            if (m->at >= m->len) return bad(m, "the weights file ends in the middle of its pickle");
            m->at = s1;
            while (m->at < m->len && m->b[m->at] != '\n') m->at++;
            if (m->at >= m->len) return bad(m, "the weights file ends in the middle of its pickle");
            e1 = m->at++;
            if (global(m, m->b + s0, s1 - 1 - s0, m->b + s1, e1 - s1) != 0) return -1;
            break;
        }
        case 0x93: {
            if ((a = pop(m)) < 0 || (b2 = pop(m)) < 0) return -1;
            if (m->v[a].kind != V_STR || m->v[b2].kind != V_STR) return bad(m, "the weights file is not a pickle this reader can follow");
            if (global(m, m->v[b2].s, m->v[b2].len, m->v[a].s, m->v[a].len) != 0) return -1;
            break;
        }
        case 'R':
            if (reduce(m) != 0) return -1;
            break;
        case 'Q':
            if (storage(m) != 0) return -1;
            break;
        case 'b': /* something set on what was made: not needed */
            if (pop(m) < 0 || top(m) < 0) return -1;
            break;
        case 's':
            if ((a = pop(m)) < 0 || (b2 = pop(m)) < 0 || (c = top(m)) < 0) return -1;
            if (m->v[c].kind != V_DICT) return bad(m, "the weights file is not a pickle this reader can follow");
            if (add_item(m, c, b2) != 0 || add_item(m, c, a) != 0) return -1;
            break;
        case 'u': {
            int at = m->ns - 1;
            while (at >= 0 && m->v[m->stack[at]].kind != V_MARK) at--;
            if (at < 1 || m->v[m->stack[at - 1]].kind != V_DICT || (m->ns - 1 - at) % 2 != 0)
                return bad(m, "the weights file is not a pickle this reader can follow");
            if (to_mark(m, m->stack[at - 1]) != 0) return -1;
            break;
        }
        case 'a':
            if ((a = pop(m)) < 0 || (c = top(m)) < 0) return -1;
            if (m->v[c].kind != V_LIST) return bad(m, "the weights file is not a pickle this reader can follow");
            if (add_item(m, c, a) != 0) return -1;
            break;
        case 'e': {
            int at = m->ns - 1;
            while (at >= 0 && m->v[m->stack[at]].kind != V_MARK) at--;
            if (at < 1 || m->v[m->stack[at - 1]].kind != V_LIST) return bad(m, "the weights file is not a pickle this reader can follow");
            if (to_mark(m, m->stack[at - 1]) != 0) return -1;
            break;
        }
        default: return bad(m, "the weights file has an instruction this reader does not take");
        }
    }
}

static int dict_get(const vm *m, int dict, const char *key)
{
    const value *d = &m->v[dict];
    int found = -1;
    if (d->kind != V_DICT) return -1;
    for (int i = 0; i + 1 < d->n; i += 2)
        if (is_text(&m->v[d->items[i]], key)) found = d->items[i + 1]; /* the last one set counts */
    return found;
}

/* ---------- what is handed out ------------------------------------------ */

typedef struct {
    char *key;
    long *v;
    int n;
} numbers;

struct an_pth {
    unsigned char *own; /* the file, if it was read here */
    an_pth_tensor *t;
    char **names;
    float **copies; /* of tensors that lay askew in the file */
    int n;
    numbers *num;
    int n_num;
};

void an_pth_free(an_pth *p)
{
    if (!p) return;
    for (int i = 0; i < p->n; i++) {
        free(p->names ? p->names[i] : NULL);
        free(p->copies ? p->copies[i] : NULL);
    }
    for (int i = 0; i < p->n_num; i++) {
        free(p->num[i].key);
        free(p->num[i].v);
    }
    free(p->t);
    free(p->names);
    free(p->copies);
    free(p->num);
    free(p->own);
    free(p);
}

static char *text_of(const value *v)
{
    char *s = (char *)malloc(v->len + 1);
    if (!s) return NULL;
    memcpy(s, v->s, v->len);
    s[v->len] = '\0';
    return s;
}

/* The whole numbers that stand under text keys, here and in dicts below.
 * A dict is gone through once (seen[] marks it): a file can hold one in
 * many places, and in itself, and going through it at each would take
 * longer than anybody waits. */
static int gather_numbers(const vm *m, int dict, int depth, unsigned char *seen, an_pth *p)
{
    const value *d = &m->v[dict];
    if (d->kind != V_DICT || depth > 6 || seen[dict]) return 0;
    seen[dict] = 1;
    for (int i = 0; i + 1 < d->n; i += 2) {
        const value *k = &m->v[d->items[i]], *val = &m->v[d->items[i + 1]];
        int n = val->kind == V_INT ? 1 : val->kind == V_LIST || val->kind == V_TUPLE ? val->n : -1, whole = n > 0 && n <= 64;
        if (k->kind != V_STR) continue;
        if (val->kind == V_DICT) {
            if (gather_numbers(m, d->items[i + 1], depth + 1, seen, p) != 0) return -1;
            continue;
        }
        for (int j = 0; whole && val->kind != V_INT && j < n; j++) whole = m->v[val->items[j]].kind == V_INT;
        if (!whole || p->n_num >= 4096) continue;
        if (p->n_num % 64 == 0) {
            numbers *nn = (numbers *)realloc(p->num, (size_t)(p->n_num + 64) * sizeof(numbers));
            if (!nn) return -1;
            p->num = nn;
        }
        p->num[p->n_num].key = text_of(k);
        p->num[p->n_num].v = (long *)malloc((size_t)n * sizeof(long));
        p->num[p->n_num].n = n;
        p->n_num++;
        if (!p->num[p->n_num - 1].key || !p->num[p->n_num - 1].v) return -1;
        for (int j = 0; j < n; j++) {
            long long x = val->kind == V_INT ? val->i : m->v[val->items[j]].i;
            p->num[p->n_num - 1].v[j] = x > 0x7fffffff ? 0x7fffffff : x < -0x7fffffff ? -0x7fffffff : (long)x;
        }
    }
    return 0;
}

an_pth *an_pth_read(const unsigned char *bytes, size_t len, char *err, size_t errlen)
{
    static const uint16_t ONE = 1;
    zip z;
    vm m;
    an_pth *p = NULL;
    const zentry *pkl = NULL, *order;
    size_t prefix = 0;
    int root, dict, count = 0;
    char entry[400];
    memset(&m, 0, sizeof(m));
    if (*(const unsigned char *)&ONE != 1) return (an_pth *)fail(err, errlen, "this computer stores numbers the other way round than a weights file does");
    if (zip_open(&z, bytes, len) != 0) {
        free(z.e);
        return (an_pth *)fail(err, errlen, "not a weights file as PyTorch writes them");
    }
    for (size_t i = 0; i < z.n; i++) {
        const zentry *e = &z.e[i];
        if (e->name_len >= 8 && memcmp(e->name + e->name_len - 8, "data.pkl", 8) == 0 && (e->name_len == 8 || e->name[e->name_len - 9] == '/')) {
            if (pkl) {
                pkl = NULL;
                break;
            }
            pkl = e;
        }
    }
    if (!pkl || pkl->method != 0 || pkl->name_len - 8 > sizeof(entry) - 120 || pkl->size > ((size_t)1 << 26)) {
        free(z.e);
        return (an_pth *)fail(err, errlen, "not a weights file as PyTorch writes them");
    }
    prefix = pkl->name_len - 8;
    memcpy(entry, pkl->name, prefix);
    memcpy(entry + prefix, "byteorder", 9);
    order = zip_find(&z, entry, prefix + 9);
    if (order && (order->method != 0 || order->size != 6 || memcmp(bytes + order->at, "little", 6) != 0)) {
        free(z.e);
        return (an_pth *)fail(err, errlen, "the weights file stores its numbers the other way round, which this reader does not take");
    }
    m.b = bytes + pkl->at, m.len = (size_t)pkl->size;
    root = run(&m);
    if (root >= 0) {
        dict = dict_get(&m, root, "state_dict");
        if (dict < 0 || m.v[dict].kind != V_DICT) dict = root;
        if (m.v[dict].kind != V_DICT) root = bad(&m, "the weights file holds no tensors by name");
    }
    if (root < 0) goto out;
    p = (an_pth *)calloc(1, sizeof(*p));
    for (int i = 0; i + 1 < m.v[dict].n; i += 2) count += m.v[m.v[dict].items[i + 1]].kind == V_TENSOR;
    if (p) {
        p->t = (an_pth_tensor *)calloc((size_t)count + 1, sizeof(an_pth_tensor));
        p->names = (char **)calloc((size_t)count + 1, sizeof(char *));
        p->copies = (float **)calloc((size_t)count + 1, sizeof(float *));
    }
    if (!p || !p->t || !p->names || !p->copies) {
        bad(&m, "out of memory");
        goto out;
    }
    for (int i = 0; i + 1 < m.v[dict].n; i += 2) {
        const value *k = &m.v[m.v[dict].items[i]], *t = &m.v[m.v[dict].items[i + 1]], *st;
        const zentry *e;
        an_pth_tensor *o = &p->t[p->n];
        unsigned long long n = 1;
        if (t->kind != V_TENSOR || k->kind != V_STR) continue;
        st = &m.v[t->ref];
        if (t->dims < 0 || st->ref != G_FLOATS) continue; /* not for this reader, and not needed by it */
        for (int d = 0; d < t->dims; d++) n *= (unsigned long long)t->shape[d];
        if (st->len > 100) {
            bad(&m, "the weights file is not a pickle this reader can follow");
            goto out;
        }
        memcpy(entry + prefix, "data/", 5);
        memcpy(entry + prefix + 5, st->s, st->len);
        e = zip_find(&z, entry, prefix + 5 + st->len);
        if (!e || e->method != 0 || t->i < 0 || (unsigned long long)t->i > e->size / 4 || n > e->size / 4 - (unsigned long long)t->i) {
            bad(&m, "the weights file names numbers that are not in it");
            goto out;
        }
        if (!(p->names[p->n] = text_of(k))) {
            bad(&m, "out of memory");
            goto out;
        }
        o->name = p->names[p->n];
        o->dims = t->dims;
        for (int d = 0; d < t->dims; d++) o->shape[d] = (int)t->shape[d];
        o->count = (size_t)n;
        o->data = (const float *)(const void *)(bytes + e->at + (size_t)t->i * 4);
        if ((uintptr_t)(bytes + e->at) % sizeof(float) != 0) { /* askew: a copy that lies straight */
            p->copies[p->n] = (float *)malloc((size_t)(n ? n : 1) * sizeof(float));
            if (!p->copies[p->n]) {
                p->n++;
                bad(&m, "out of memory");
                goto out;
            }
            memcpy(p->copies[p->n], bytes + e->at + (size_t)t->i * 4, (size_t)n * 4);
            o->data = p->copies[p->n];
        }
        p->n++;
    }
    {
        unsigned char *seen = (unsigned char *)calloc((size_t)m.nv + 1, 1);
        if (!seen || gather_numbers(&m, root, 0, seen, p) != 0) bad(&m, "out of memory");
        else if (p->n == 0) bad(&m, "the weights file holds no tensors by name");
        free(seen);
    }
out:
    for (int i = 0; i < m.nv; i++) free(m.v[i].items);
    free(m.v);
    free(m.stack);
    free(m.memo);
    free(z.e);
    if (m.why[0]) {
        an_pth_free(p);
        return (an_pth *)fail(err, errlen, m.why);
    }
    return p;
}

an_pth *an_pth_open(const char *path, char *err, size_t errlen)
{
    FILE *f = an_fopen(path, "rb");
    unsigned char *b = NULL;
    size_t len = 0, cap = 0;
    an_pth *p;
    char why[300];
    if (!f) {
        snprintf(why, sizeof(why), "%.200s could not be opened", path);
        return (an_pth *)fail(err, errlen, why);
    }
    for (;;) {
        size_t got;
        if (len == cap) {
            size_t more = cap ? cap * 2 : (size_t)1 << 22;
            unsigned char *nb = more > cap ? (unsigned char *)realloc(b, more) : NULL;
            if (!nb) {
                free(b);
                fclose(f);
                return (an_pth *)fail(err, errlen, "out of memory");
            }
            b = nb, cap = more;
        }
        got = fread(b + len, 1, cap - len, f);
        len += got;
        if (got == 0) break;
    }
    if (ferror(f)) {
        free(b);
        fclose(f);
        snprintf(why, sizeof(why), "%.200s could not be read", path);
        return (an_pth *)fail(err, errlen, why);
    }
    fclose(f);
    if (len && len < cap) { /* give back what the doubling took too much */
        unsigned char *nb = (unsigned char *)realloc(b, len);
        if (nb) b = nb;
    }
    p = an_pth_read(b, len, why, sizeof(why));
    if (!p) {
        char full[600];
        free(b);
        snprintf(full, sizeof(full), "%.200s: %s", path, why);
        return (an_pth *)fail(err, errlen, full);
    }
    p->own = b;
    return p;
}

int an_pth_count(const an_pth *p) { return p ? p->n : 0; }
const an_pth_tensor *an_pth_at(const an_pth *p, int i) { return p && i >= 0 && i < p->n ? &p->t[i] : NULL; }

const an_pth_tensor *an_pth_find(const an_pth *p, const char *name)
{
    for (int i = 0; p && i < p->n; i++)
        if (strcmp(p->t[i].name, name) == 0) return &p->t[i];
    return NULL;
}

int an_pth_numbers(const an_pth *p, const char *key, long *out, int max)
{
    for (int i = 0; p && i < p->n_num; i++)
        if (strcmp(p->num[i].key, key) == 0) {
            if (p->num[i].n > max) return -1;
            memcpy(out, p->num[i].v, (size_t)p->num[i].n * sizeof(long));
            return p->num[i].n;
        }
    return 0;
}
