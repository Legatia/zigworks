/* mediatoros/json.h - minimal JSON reader and writer.
 *
 * Small on purpose: the daemon parses input from untrusted agents, so the
 * parser has hard limits (depth, size) and never recurses without a bound.
 */
#ifndef MEDIATOROS_JSON_H
#define MEDIATOROS_JSON_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define AN_JSON_MAX_DEPTH 64
#define AN_JSON_MAX_BYTES (4u * 1024u * 1024u)

typedef enum { AN_J_NULL, AN_J_BOOL, AN_J_NUM, AN_J_STR, AN_J_ARR, AN_J_OBJ } an_jtype;

typedef struct an_json an_json;
struct an_json {
    an_jtype type;
    union {
        int boolean;
        double num;
        struct { char *s; size_t len; } str;              /* NUL-terminated */
        struct { an_json **items; size_t n; } arr;
        struct { char **keys; an_json **vals; size_t n; } obj;
    } u;
    const char *raw; /* a number's text as it was written, if num may not reproduce it; else NULL */
};

/* A parsed document. Owns every node; free it with an_jdoc_free. */
typedef struct an_jdoc an_jdoc;

/* Returns NULL on error and writes a short message into err (if not NULL).
 * The text must be valid UTF-8. */
an_jdoc *an_json_parse(const char *text, size_t len, char *err, size_t errlen);
const an_json *an_jdoc_root(const an_jdoc *d);
void an_jdoc_free(an_jdoc *d);

/* Accessors. All accept NULL and fall back to the default. */
const an_json *an_json_get(const an_json *obj, const char *key);
const char *an_json_str(const an_json *v, const char *dflt);
double an_json_num(const an_json *v, double dflt);
int an_json_bool(const an_json *v, int dflt);
/* 1 if v is a number with an exact integer value in [lo, hi]. */
int an_json_int(const an_json *v, long long lo, long long hi, long long *out);

/* Growable string buffer used for all JSON output. */
typedef struct {
    char *buf;
    size_t len, cap;
    int oom; /* set once an allocation fails; later writes are dropped */
} an_sb;

void an_sb_init(an_sb *sb);
void an_sb_free(an_sb *sb);
void an_sb_clear(an_sb *sb);
void an_sb_putn(an_sb *sb, const char *s, size_t n);
void an_sb_puts(an_sb *sb, const char *s);
void an_sb_printf(an_sb *sb, const char *fmt, ...)
#if defined(__GNUC__)
    __attribute__((format(printf, 2, 3)))
#endif
    ;
void an_sb_json_str(an_sb *sb, const char *s);        /* quoted and escaped; bytes that are not UTF-8 become U+FFFD */
void an_sb_json_num(an_sb *sb, double v);             /* non-finite -> null */
void an_sb_json_value(an_sb *sb, const an_json *v);   /* serialize a tree */

/* Number of leading bytes of s that form complete, well-formed UTF-8. */
size_t an_utf8_valid_len(const char *s, size_t n);

/* Copy with truncation; always NUL-terminates. Returns 0 if it fit. */
int an_strlcpy(char *dst, const char *src, size_t dstlen);

#ifdef __cplusplus
}
#endif
#endif
