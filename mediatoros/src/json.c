#include "mediatoros/json.h"

#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* ---------- arena ---------------------------------------------------- */

typedef struct chunk {
    struct chunk *next;
    size_t used, cap;
} chunk;

#define CHUNK_HDR ((sizeof(chunk) + 15u) & ~(size_t)15u)
#define CHUNK_MIN 16384u

struct an_jdoc {
    chunk *head;
    an_json *root;
};

static void *arena_alloc(an_jdoc *d, size_t n)
{
    if (n > AN_JSON_MAX_BYTES * 64u) return NULL;
    n = (n + 15u) & ~(size_t)15u;
    if (n == 0) n = 16;
    if (!d->head || d->head->cap - d->head->used < n) {
        size_t cap = n > CHUNK_MIN ? n : CHUNK_MIN;
        chunk *c = (chunk *)malloc(CHUNK_HDR + cap);
        if (!c) return NULL;
        c->next = d->head;
        c->used = 0;
        c->cap = cap;
        d->head = c;
    }
    void *p = (char *)d->head + CHUNK_HDR + d->head->used;
    d->head->used += n;
    return p;
}

void an_jdoc_free(an_jdoc *d)
{
    if (!d) return;
    chunk *c = d->head;
    while (c) {
        chunk *next = c->next;
        free(c);
        c = next;
    }
    free(d);
}

const an_json *an_jdoc_root(const an_jdoc *d) { return d ? d->root : NULL; }

/* ---------- UTF-8 ----------------------------------------------------- */

/* Length of the well-formed character at s, or 0 if there is none. Stops at
 * the first byte that is not a continuation, so it never reads past a NUL. */
static size_t utf8_char_len(const unsigned char *s, size_t n)
{
    size_t need;
    unsigned cp;
    if (n == 0) return 0;
    if (s[0] < 0x80) return 1;
    if (s[0] >= 0xC2 && s[0] <= 0xDF) {
        need = 1;
        cp = s[0] & 0x1Fu;
    } else if (s[0] >= 0xE0 && s[0] <= 0xEF) {
        need = 2;
        cp = s[0] & 0x0Fu;
    } else if (s[0] >= 0xF0 && s[0] <= 0xF4) {
        need = 3;
        cp = s[0] & 0x07u;
    } else {
        return 0;
    }
    if (n <= need) return 0;
    for (size_t k = 1; k <= need; k++) {
        if ((s[k] & 0xC0u) != 0x80u) return 0;
        cp = (cp << 6) | (s[k] & 0x3Fu);
    }
    if ((need == 2 && cp < 0x800) || (need == 3 && cp < 0x10000) || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))
        return 0;
    return need + 1;
}

size_t an_utf8_valid_len(const char *s, size_t n)
{
    size_t i = 0, k;
    while (i < n && (k = utf8_char_len((const unsigned char *)s + i, n - i)) > 0) i += k;
    return i;
}

/* ---------- parser --------------------------------------------------- */

typedef struct {
    const char *p, *end;
    an_jdoc *doc;
    int depth;
    const char *err;
} pstate;

static an_json *parse_value(pstate *ps);

static void skip_ws(pstate *ps)
{
    while (ps->p < ps->end) {
        char c = *ps->p;
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') ps->p++;
        else break;
    }
}

static an_json *new_node(pstate *ps, an_jtype t)
{
    an_json *v = (an_json *)arena_alloc(ps->doc, sizeof(an_json));
    if (!v) {
        ps->err = "out of memory";
        return NULL;
    }
    memset(v, 0, sizeof(*v));
    v->type = t;
    return v;
}

static int hex4(const char *p, unsigned *out)
{
    unsigned v = 0;
    for (int i = 0; i < 4; i++) {
        char c = p[i];
        unsigned d;
        if (c >= '0' && c <= '9') d = (unsigned)(c - '0');
        else if (c >= 'a' && c <= 'f') d = (unsigned)(c - 'a') + 10u;
        else if (c >= 'A' && c <= 'F') d = (unsigned)(c - 'A') + 10u;
        else return 0;
        v = (v << 4) | d;
    }
    *out = v;
    return 1;
}

static size_t utf8_put(char *o, unsigned cp)
{
    if (cp < 0x80) {
        o[0] = (char)cp;
        return 1;
    }
    if (cp < 0x800) {
        o[0] = (char)(0xC0 | (cp >> 6));
        o[1] = (char)(0x80 | (cp & 0x3F));
        return 2;
    }
    if (cp < 0x10000) {
        o[0] = (char)(0xE0 | (cp >> 12));
        o[1] = (char)(0x80 | ((cp >> 6) & 0x3F));
        o[2] = (char)(0x80 | (cp & 0x3F));
        return 3;
    }
    o[0] = (char)(0xF0 | (cp >> 18));
    o[1] = (char)(0x80 | ((cp >> 12) & 0x3F));
    o[2] = (char)(0x80 | ((cp >> 6) & 0x3F));
    o[3] = (char)(0x80 | (cp & 0x3F));
    return 4;
}

/* Parses a string starting at the opening quote. */
static int parse_string(pstate *ps, char **out, size_t *outlen)
{
    const char *s = ps->p + 1;
    const char *q = s;
    /* find the closing quote so the decoded size can be bounded up front */
    for (;;) {
        if (q >= ps->end) {
            ps->err = "unterminated string";
            return 0;
        }
        if (*q == '"') break;
        if (*q == '\\') {
            q++;
            if (q >= ps->end) {
                ps->err = "unterminated string";
                return 0;
            }
        }
        q++;
    }
    size_t raw = (size_t)(q - s);
    /* A decoded string is never longer than its raw form: every escape
     * shrinks (\uXXXX is 6 bytes -> at most 3; a surrogate pair is 12 -> 4). */
    char *buf = (char *)arena_alloc(ps->doc, raw + 1);
    if (!buf) {
        ps->err = "out of memory";
        return 0;
    }
    size_t n = 0;
    const char *p = s;
    while (p < q) {
        unsigned char c = (unsigned char)*p;
        if (c < 0x20) {
            ps->err = "control character in string";
            return 0;
        }
        if (c != '\\') {
            buf[n++] = (char)c;
            p++;
            continue;
        }
        p++; /* the scan above guarantees p < q here */
        switch (*p) {
        case '"': buf[n++] = '"'; p++; break;
        case '\\': buf[n++] = '\\'; p++; break;
        case '/': buf[n++] = '/'; p++; break;
        case 'b': buf[n++] = '\b'; p++; break;
        case 'f': buf[n++] = '\f'; p++; break;
        case 'n': buf[n++] = '\n'; p++; break;
        case 'r': buf[n++] = '\r'; p++; break;
        case 't': buf[n++] = '\t'; p++; break;
        case 'u': {
            unsigned cp;
            if (q - p < 5 || !hex4(p + 1, &cp)) {
                ps->err = "bad \\u escape";
                return 0;
            }
            p += 5;
            if (cp >= 0xD800 && cp <= 0xDBFF) {
                unsigned lo;
                if (q - p < 6 || p[0] != '\\' || p[1] != 'u' || !hex4(p + 2, &lo) ||
                    lo < 0xDC00 || lo > 0xDFFF) {
                    ps->err = "unpaired surrogate";
                    return 0;
                }
                p += 6;
                cp = 0x10000u + ((cp - 0xD800u) << 10) + (lo - 0xDC00u);
            } else if (cp >= 0xDC00 && cp <= 0xDFFF) {
                ps->err = "unpaired surrogate";
                return 0;
            }
            if (cp == 0) {
                ps->err = "\\u0000 is not supported";
                return 0;
            }
            n += utf8_put(buf + n, cp);
            break;
        }
        default:
            ps->err = "bad escape";
            return 0;
        }
    }
    buf[n] = '\0';
    *out = buf;
    *outlen = n;
    ps->p = q + 1;
    return 1;
}

static int is_digit(char c) { return c >= '0' && c <= '9'; }

static an_json *parse_number(pstate *ps)
{
    const char *s = ps->p, *q = s, *end = ps->end;
    if (q < end && *q == '-') q++;
    if (q >= end) goto bad;
    if (*q == '0') q++;
    else if (*q >= '1' && *q <= '9') {
        while (q < end && is_digit(*q)) q++;
    } else goto bad;
    if (q < end && *q == '.') {
        q++;
        if (q >= end || !is_digit(*q)) goto bad;
        while (q < end && is_digit(*q)) q++;
    }
    if (q < end && (*q == 'e' || *q == 'E')) {
        q++;
        if (q < end && (*q == '+' || *q == '-')) q++;
        if (q >= end || !is_digit(*q)) goto bad;
        while (q < end && is_digit(*q)) q++;
    }
    {
        char buf[64];
        size_t len = (size_t)(q - s);
        if (len >= sizeof(buf)) {
            ps->err = "number too long";
            return NULL;
        }
        memcpy(buf, s, len);
        buf[len] = '\0';
        double v = strtod(buf, NULL);
        if (!isfinite(v)) {
            ps->err = "number out of range";
            return NULL;
        }
        an_json *node = new_node(ps, AN_J_NUM);
        if (!node) return NULL;
        node->u.num = v;
        /* A double holds every integer of up to 15 digits. Anything else keeps
         * its text, so a request id comes back exactly as it was sent. */
        size_t digits = 0;
        while (digits < len && (is_digit(buf[digits]) || (digits == 0 && buf[0] == '-'))) digits++;
        if (digits < len || len > 15) {
            char *raw = (char *)arena_alloc(ps->doc, len + 1);
            if (!raw) {
                ps->err = "out of memory";
                return NULL;
            }
            memcpy(raw, buf, len + 1);
            node->raw = raw;
        }
        ps->p = q;
        return node;
    }
bad:
    ps->err = "bad number";
    return NULL;
}

static int push_ptr(void ***vec, size_t *n, size_t *cap, void *item)
{
    if (*n == *cap) {
        size_t ncap = *cap ? *cap * 2 : 8;
        void **nv = (void **)realloc(*vec, ncap * sizeof(void *));
        if (!nv) return 0;
        *vec = nv;
        *cap = ncap;
    }
    (*vec)[(*n)++] = item;
    return 1;
}

static an_json *parse_array(pstate *ps)
{
    void **tmp = NULL;
    size_t n = 0, cap = 0;
    an_json *node = NULL;

    if (++ps->depth > AN_JSON_MAX_DEPTH) {
        ps->err = "nesting too deep";
        return NULL;
    }
    ps->p++; /* '[' */
    skip_ws(ps);
    if (ps->p < ps->end && *ps->p == ']') {
        ps->p++;
    } else {
        for (;;) {
            an_json *v = parse_value(ps);
            if (!v) goto fail;
            if (!push_ptr(&tmp, &n, &cap, v)) {
                ps->err = "out of memory";
                goto fail;
            }
            skip_ws(ps);
            if (ps->p >= ps->end) {
                ps->err = "unterminated array";
                goto fail;
            }
            if (*ps->p == ',') {
                ps->p++;
                continue;
            }
            if (*ps->p == ']') {
                ps->p++;
                break;
            }
            ps->err = "expected ',' or ']'";
            goto fail;
        }
    }
    node = new_node(ps, AN_J_ARR);
    if (!node) goto fail;
    if (n) {
        node->u.arr.items = (an_json **)arena_alloc(ps->doc, n * sizeof(an_json *));
        if (!node->u.arr.items) {
            ps->err = "out of memory";
            goto fail;
        }
        memcpy(node->u.arr.items, tmp, n * sizeof(an_json *));
    }
    node->u.arr.n = n;
    free(tmp);
    ps->depth--;
    return node;
fail:
    free(tmp);
    return NULL;
}

static an_json *parse_object(pstate *ps)
{
    void **keys = NULL, **vals = NULL;
    size_t nk = 0, ck = 0, nv = 0, cv = 0;
    an_json *node = NULL;

    if (++ps->depth > AN_JSON_MAX_DEPTH) {
        ps->err = "nesting too deep";
        return NULL;
    }
    ps->p++; /* '{' */
    skip_ws(ps);
    if (ps->p < ps->end && *ps->p == '}') {
        ps->p++;
    } else {
        for (;;) {
            char *k;
            size_t klen;
            skip_ws(ps);
            if (ps->p >= ps->end || *ps->p != '"') {
                ps->err = "expected object key";
                goto fail;
            }
            if (!parse_string(ps, &k, &klen)) goto fail;
            skip_ws(ps);
            if (ps->p >= ps->end || *ps->p != ':') {
                ps->err = "expected ':'";
                goto fail;
            }
            ps->p++;
            an_json *v = parse_value(ps);
            if (!v) goto fail;
            if (!push_ptr(&keys, &nk, &ck, k) || !push_ptr(&vals, &nv, &cv, v)) {
                ps->err = "out of memory";
                goto fail;
            }
            skip_ws(ps);
            if (ps->p >= ps->end) {
                ps->err = "unterminated object";
                goto fail;
            }
            if (*ps->p == ',') {
                ps->p++;
                continue;
            }
            if (*ps->p == '}') {
                ps->p++;
                break;
            }
            ps->err = "expected ',' or '}'";
            goto fail;
        }
    }
    node = new_node(ps, AN_J_OBJ);
    if (!node) goto fail;
    if (nk) {
        node->u.obj.keys = (char **)arena_alloc(ps->doc, nk * sizeof(char *));
        node->u.obj.vals = (an_json **)arena_alloc(ps->doc, nk * sizeof(an_json *));
        if (!node->u.obj.keys || !node->u.obj.vals) {
            ps->err = "out of memory";
            goto fail;
        }
        memcpy(node->u.obj.keys, keys, nk * sizeof(char *));
        memcpy(node->u.obj.vals, vals, nk * sizeof(an_json *));
    }
    node->u.obj.n = nk;
    free(keys);
    free(vals);
    ps->depth--;
    return node;
fail:
    free(keys);
    free(vals);
    return NULL;
}

static int match_lit(pstate *ps, const char *lit)
{
    size_t n = strlen(lit);
    if ((size_t)(ps->end - ps->p) < n || memcmp(ps->p, lit, n) != 0) return 0;
    ps->p += n;
    return 1;
}

static an_json *parse_value(pstate *ps)
{
    skip_ws(ps);
    if (ps->p >= ps->end) {
        ps->err = "unexpected end of input";
        return NULL;
    }
    char c = *ps->p;
    if (c == '{') return parse_object(ps);
    if (c == '[') return parse_array(ps);
    if (c == '"') {
        char *s;
        size_t len;
        if (!parse_string(ps, &s, &len)) return NULL;
        an_json *v = new_node(ps, AN_J_STR);
        if (!v) return NULL;
        v->u.str.s = s;
        v->u.str.len = len;
        return v;
    }
    if (c == '-' || is_digit(c)) return parse_number(ps);
    if (c == 't' && match_lit(ps, "true")) {
        an_json *v = new_node(ps, AN_J_BOOL);
        if (v) v->u.boolean = 1;
        return v;
    }
    if (c == 'f' && match_lit(ps, "false")) {
        an_json *v = new_node(ps, AN_J_BOOL);
        if (v) v->u.boolean = 0;
        return v;
    }
    if (c == 'n' && match_lit(ps, "null")) return new_node(ps, AN_J_NULL);
    ps->err = "unexpected character";
    return NULL;
}

an_jdoc *an_json_parse(const char *text, size_t len, char *err, size_t errlen)
{
    const char *msg = NULL;
    an_jdoc *d = NULL;
    if (err && errlen) err[0] = '\0';
    if (!text) {
        msg = "no input";
        goto fail;
    }
    if (len > AN_JSON_MAX_BYTES) {
        msg = "input too large";
        goto fail;
    }
    if (an_utf8_valid_len(text, len) != len) {
        msg = "input is not valid UTF-8";
        goto fail;
    }
    d = (an_jdoc *)calloc(1, sizeof(*d));
    if (!d) {
        msg = "out of memory";
        goto fail;
    }
    {
        pstate ps;
        ps.p = text;
        ps.end = text + len;
        ps.doc = d;
        ps.depth = 0;
        ps.err = NULL;
        d->root = parse_value(&ps);
        if (!d->root) {
            msg = ps.err ? ps.err : "parse error";
            goto fail;
        }
        skip_ws(&ps);
        if (ps.p != ps.end) {
            msg = "trailing data after value";
            goto fail;
        }
    }
    return d;
fail:
    if (err && errlen) an_strlcpy(err, msg, errlen);
    an_jdoc_free(d);
    return NULL;
}

/* ---------- accessors ------------------------------------------------ */

const an_json *an_json_get(const an_json *obj, const char *key)
{
    if (!obj || obj->type != AN_J_OBJ || !key) return NULL;
    for (size_t i = 0; i < obj->u.obj.n; i++)
        if (strcmp(obj->u.obj.keys[i], key) == 0) return obj->u.obj.vals[i];
    return NULL;
}

const char *an_json_str(const an_json *v, const char *dflt)
{
    return (v && v->type == AN_J_STR) ? v->u.str.s : dflt;
}

double an_json_num(const an_json *v, double dflt)
{
    return (v && v->type == AN_J_NUM) ? v->u.num : dflt;
}

int an_json_bool(const an_json *v, int dflt)
{
    return (v && v->type == AN_J_BOOL) ? v->u.boolean : dflt;
}

int an_json_int(const an_json *v, long long lo, long long hi, long long *out)
{
    if (!v || v->type != AN_J_NUM) return 0;
    double x = v->u.num;
    if (x != floor(x)) return 0;
    if (x < -9007199254740992.0 || x > 9007199254740992.0) return 0;
    if (x < (double)lo || x > (double)hi) return 0;
    if (out) *out = (long long)x;
    return 1;
}

/* ---------- writer --------------------------------------------------- */

void an_sb_init(an_sb *sb)
{
    sb->buf = NULL;
    sb->len = sb->cap = 0;
    sb->oom = 0;
}

void an_sb_free(an_sb *sb)
{
    free(sb->buf);
    an_sb_init(sb);
}

void an_sb_clear(an_sb *sb)
{
    sb->len = 0;
    sb->oom = 0; /* a new start: one failed allocation must not mute every later use */
    if (sb->buf) sb->buf[0] = '\0';
}

static int sb_reserve(an_sb *sb, size_t extra)
{
    if (sb->oom) return 0;
    if (extra > (size_t)-1 - sb->len - 1) {
        sb->oom = 1;
        return 0;
    }
    size_t need = sb->len + extra + 1;
    if (need <= sb->cap) return 1;
    size_t ncap = sb->cap ? sb->cap : 256;
    while (ncap < need) {
        if (ncap > (size_t)-1 / 2) {
            ncap = need;
            break;
        }
        ncap *= 2;
    }
    char *nb = (char *)realloc(sb->buf, ncap);
    if (!nb) {
        sb->oom = 1;
        return 0;
    }
    sb->buf = nb;
    sb->cap = ncap;
    return 1;
}

void an_sb_putn(an_sb *sb, const char *s, size_t n)
{
    if (!sb_reserve(sb, n)) return;
    if (n) memcpy(sb->buf + sb->len, s, n);
    sb->len += n;
    sb->buf[sb->len] = '\0';
}

void an_sb_puts(an_sb *sb, const char *s) { an_sb_putn(sb, s, strlen(s)); }

void an_sb_printf(an_sb *sb, const char *fmt, ...)
{
    va_list ap, ap2;
    va_start(ap, fmt);
    va_copy(ap2, ap);
    int n = vsnprintf(NULL, 0, fmt, ap);
    va_end(ap);
    if (n < 0 || !sb_reserve(sb, (size_t)n)) {
        va_end(ap2);
        return;
    }
    vsnprintf(sb->buf + sb->len, (size_t)n + 1, fmt, ap2);
    va_end(ap2);
    sb->len += (size_t)n;
}

void an_sb_json_str(an_sb *sb, const char *s)
{
    if (!s) {
        an_sb_puts(sb, "null");
        return;
    }
    an_sb_putn(sb, "\"", 1);
    const char *run = s;
    for (const char *p = s;; p++) {
        unsigned char c = (unsigned char)*p;
        const char *esc = NULL;
        char ubuf[8];
        if (c == '\0') {
            an_sb_putn(sb, run, (size_t)(p - run));
            break;
        }
        switch (c) {
        case '"': esc = "\\\""; break;
        case '\\': esc = "\\\\"; break;
        case '\n': esc = "\\n"; break;
        case '\r': esc = "\\r"; break;
        case '\t': esc = "\\t"; break;
        case '\b': esc = "\\b"; break;
        case '\f': esc = "\\f"; break;
        default:
            if (c < 0x20) {
                snprintf(ubuf, sizeof(ubuf), "\\u%04x", (unsigned)c);
                esc = ubuf;
            } else if (c >= 0x80) {
                size_t k = utf8_char_len((const unsigned char *)p, 4); /* the NUL ends it if fewer remain */
                if (k) p += k - 1;
                else esc = "\\ufffd";
            }
        }
        if (esc) {
            an_sb_putn(sb, run, (size_t)(p - run));
            an_sb_puts(sb, esc);
            run = p + 1;
        }
    }
    an_sb_putn(sb, "\"", 1);
}

void an_sb_json_num(an_sb *sb, double v)
{
    if (!isfinite(v)) an_sb_puts(sb, "null");
    else if (v == floor(v) && fabs(v) < 1e15) an_sb_printf(sb, "%.0f", v);
    else an_sb_printf(sb, "%.17g", v);
}

void an_sb_json_value(an_sb *sb, const an_json *v)
{
    if (!v) {
        an_sb_puts(sb, "null");
        return;
    }
    switch (v->type) {
    case AN_J_NULL: an_sb_puts(sb, "null"); break;
    case AN_J_BOOL: an_sb_puts(sb, v->u.boolean ? "true" : "false"); break;
    case AN_J_NUM:
        if (v->raw) an_sb_puts(sb, v->raw);
        else an_sb_json_num(sb, v->u.num);
        break;
    case AN_J_STR: an_sb_json_str(sb, v->u.str.s); break;
    case AN_J_ARR:
        an_sb_putn(sb, "[", 1);
        for (size_t i = 0; i < v->u.arr.n; i++) {
            if (i) an_sb_putn(sb, ",", 1);
            an_sb_json_value(sb, v->u.arr.items[i]);
        }
        an_sb_putn(sb, "]", 1);
        break;
    case AN_J_OBJ:
        an_sb_putn(sb, "{", 1);
        for (size_t i = 0; i < v->u.obj.n; i++) {
            if (i) an_sb_putn(sb, ",", 1);
            an_sb_json_str(sb, v->u.obj.keys[i]);
            an_sb_putn(sb, ":", 1);
            an_sb_json_value(sb, v->u.obj.vals[i]);
        }
        an_sb_putn(sb, "}", 1);
        break;
    }
}

int an_strlcpy(char *dst, const char *src, size_t dstlen)
{
    if (!dst || dstlen == 0) return 1;
    if (!src) src = "";
    size_t n = strlen(src);
    if (n >= dstlen) {
        memcpy(dst, src, dstlen - 1);
        dst[dstlen - 1] = '\0';
        return 1;
    }
    memcpy(dst, src, n + 1);
    return 0;
}
