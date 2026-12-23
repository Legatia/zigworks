#include "mediatoros/json.h"
#include "t.h"

#include <stdlib.h>

static an_jdoc *parse(const char *s) { return an_json_parse(s, strlen(s), NULL, 0); }

static int rejects(const char *s)
{
    char err[64];
    an_jdoc *d = an_json_parse(s, strlen(s), err, sizeof(err));
    if (d) {
        an_jdoc_free(d);
        return 0;
    }
    return err[0] != '\0'; /* a rejection always comes with a message */
}

int main(void)
{
    /* values and accessors */
    {
        an_jdoc *d = parse(" {\"a\": 1, \"b\": [true, false, null, -2.5e3], \"c\": {\"d\": \"x\"}, \"e\": 0} ");
        CHECK(d != NULL);
        const an_json *r = an_jdoc_root(d);
        CHECK(r && r->type == AN_J_OBJ && r->u.obj.n == 4);
        CHECK(an_json_num(an_json_get(r, "a"), 0) == 1.0);
        const an_json *b = an_json_get(r, "b");
        CHECK(b && b->type == AN_J_ARR && b->u.arr.n == 4);
        CHECK(an_json_bool(b->u.arr.items[0], 0) == 1);
        CHECK(an_json_bool(b->u.arr.items[1], 1) == 0);
        CHECK(b->u.arr.items[2]->type == AN_J_NULL);
        CHECK(an_json_num(b->u.arr.items[3], 0) == -2500.0);
        CHECK(strcmp(an_json_str(an_json_get(an_json_get(r, "c"), "d"), ""), "x") == 0);
        CHECK(an_json_get(r, "missing") == NULL);
        CHECK(strcmp(an_json_str(an_json_get(r, "a"), "dflt"), "dflt") == 0); /* wrong type -> default */
        long long v = -1;
        CHECK(an_json_int(an_json_get(r, "a"), 0, 10, &v) && v == 1);
        CHECK(!an_json_int(an_json_get(r, "a"), 2, 10, &v));          /* out of range */
        CHECK(!an_json_int(b->u.arr.items[0], 0, 10, &v));            /* not a number */
        an_jdoc_free(d);
    }
    /* non-integers are not ints */
    {
        an_jdoc *d = parse("[1.5, 1e300, 3]");
        const an_json *r = an_jdoc_root(d);
        CHECK(!an_json_int(r->u.arr.items[0], -100, 100, NULL));
        CHECK(!an_json_int(r->u.arr.items[1], -100, 100, NULL));
        CHECK(an_json_int(r->u.arr.items[2], -100, 100, NULL));
        an_jdoc_free(d);
    }
    /* string escapes, including a surrogate pair (U+1F600) */
    {
        an_jdoc *d = parse("\"a\\n\\t\\\"\\\\\\/\\u00e9\\ud83d\\ude00\"");
        CHECK(d != NULL);
        const char *s = an_json_str(an_jdoc_root(d), "");
        CHECK(strcmp(s, "a\n\t\"\\/\xC3\xA9\xF0\x9F\x98\x80") == 0);
        CHECK(an_jdoc_root(d)->u.str.len == strlen(s));
        an_jdoc_free(d);
    }
    /* empty containers and top-level scalars */
    {
        an_jdoc *d = parse("[]");
        CHECK(d && an_jdoc_root(d)->u.arr.n == 0);
        an_jdoc_free(d);
        d = parse("{}");
        CHECK(d && an_jdoc_root(d)->u.obj.n == 0);
        an_jdoc_free(d);
        d = parse("  42  ");
        CHECK(d && an_json_num(an_jdoc_root(d), 0) == 42.0);
        an_jdoc_free(d);
    }
    /* malformed input is rejected with a message */
    CHECK(rejects(""));
    CHECK(rejects("   "));
    CHECK(rejects("{"));
    CHECK(rejects("[1,]"));
    CHECK(rejects("[1 2]"));
    CHECK(rejects("{\"a\":1,}"));
    CHECK(rejects("{\"a\" 1}"));
    CHECK(rejects("{a:1}"));
    CHECK(rejects("\"abc"));
    CHECK(rejects("\"abc\\"));
    CHECK(rejects("\"bad \\x escape\""));
    CHECK(rejects("\"\\u12\""));
    CHECK(rejects("\"\\ud83d\""));         /* high surrogate alone */
    CHECK(rejects("\"\\ude00\""));         /* low surrogate alone */
    CHECK(rejects("\"\\ud83d\\u0041\""));  /* high surrogate + non-surrogate */
    CHECK(rejects("\"\\u0000\""));
    CHECK(rejects("\"tab\tinside\""));     /* raw control character */
    CHECK(rejects("01"));
    CHECK(rejects("1."));
    CHECK(rejects(".5"));
    CHECK(rejects("-"));
    CHECK(rejects("1e"));
    CHECK(rejects("1e999"));               /* overflows a double */
    CHECK(rejects("NaN"));
    CHECK(rejects("tru"));
    CHECK(rejects("nulll"));
    CHECK(rejects("1 2"));                 /* trailing data */
    CHECK(rejects("[1] x"));
    /* input need not be NUL-terminated: only len bytes are read */
    {
        const char buf[] = {'[', '1', ']', 'X', 'X'};
        an_jdoc *d = an_json_parse(buf, 3, NULL, 0);
        CHECK(d != NULL);
        an_jdoc_free(d);
        CHECK(an_json_parse(buf, 2, NULL, 0) == NULL);
    }
    /* nesting limit: exactly the limit parses, one more does not */
    {
        char deep[AN_JSON_MAX_DEPTH * 2 + 8];
        int n = 0;
        for (int i = 0; i < AN_JSON_MAX_DEPTH; i++) deep[n++] = '[';
        for (int i = 0; i < AN_JSON_MAX_DEPTH; i++) deep[n++] = ']';
        deep[n] = '\0';
        an_jdoc *d = parse(deep);
        CHECK(d != NULL);
        an_jdoc_free(d);
        n = 0;
        for (int i = 0; i < AN_JSON_MAX_DEPTH + 1; i++) deep[n++] = '[';
        for (int i = 0; i < AN_JSON_MAX_DEPTH + 1; i++) deep[n++] = ']';
        deep[n] = '\0';
        CHECK(rejects(deep));
    }
    /* size limit */
    {
        size_t len = (size_t)AN_JSON_MAX_BYTES + 1;
        char *big = (char *)malloc(len);
        CHECK(big != NULL);
        if (big) {
            memset(big, ' ', len);
            CHECK(an_json_parse(big, len, NULL, 0) == NULL);
            free(big);
        }
    }
    /* writer: escaping and round trip */
    {
        an_sb sb;
        an_sb_init(&sb);
        an_sb_json_str(&sb, "q\"b\\n\n\x01");
        CHECK(sb.buf && strcmp(sb.buf, "\"q\\\"b\\\\n\\n\\u0001\"") == 0);
        an_sb_clear(&sb);
        an_sb_json_num(&sb, 3.0);
        an_sb_puts(&sb, " ");
        an_sb_json_num(&sb, 0.1);
        an_sb_puts(&sb, " ");
        an_sb_json_num(&sb, HUGE_VAL);
        CHECK(strcmp(sb.buf, "3 0.10000000000000001 null") == 0);
        an_sb_free(&sb);

        const char *src = "{\"k\":[1,2.5,\"s\\n\",true,null,{\"x\":-7}],\"e\":\"\\u00e9\"}";
        an_jdoc *d = parse(src);
        CHECK(d != NULL);
        an_sb_init(&sb);
        an_sb_json_value(&sb, an_jdoc_root(d));
        an_jdoc *d2 = parse(sb.buf);
        CHECK(d2 != NULL);
        an_sb sb2;
        an_sb_init(&sb2);
        an_sb_json_value(&sb2, an_jdoc_root(d2));
        CHECK(strcmp(sb.buf, sb2.buf) == 0); /* serialise(parse(x)) is a fixed point */
        an_sb_free(&sb);
        an_sb_free(&sb2);
        an_jdoc_free(d);
        an_jdoc_free(d2);
    }
    /* UTF-8: the parser refuses text that is not, the writer replaces it */
    {
        CHECK(rejects("\"caf\xE9\""));             /* Latin-1 */
        CHECK(rejects("\"\xC3\""));                /* cut short */
        CHECK(rejects("\"\xC0\xAF\""));            /* overlong "/" */
        CHECK(rejects("\"\xE0\x80\xAF\""));        /* overlong, three bytes */
        CHECK(rejects("\"\xED\xA0\x80\""));        /* a surrogate */
        CHECK(rejects("\"\xF4\x90\x80\x80\""));    /* above U+10FFFF */
        CHECK(rejects("{\"\xFF\":1}"));           /* in a key */
        an_jdoc *d = parse("\"\xC3\xA9 \xE2\x82\xAC \xF0\x9F\x98\x80\"");
        an_sb sb;
        CHECK(d != NULL);
        an_sb_init(&sb);
        an_sb_json_value(&sb, an_jdoc_root(d));
        CHECK(sb.buf && strcmp(sb.buf, "\"\xC3\xA9 \xE2\x82\xAC \xF0\x9F\x98\x80\"") == 0); /* kept as it was */
        an_sb_clear(&sb);
        an_sb_json_str(&sb, "a\xE9" "b\xC3\xA9\xE2\x82");
        CHECK(strcmp(sb.buf, "\"a\\ufffdb\xC3\xA9\\ufffd\\ufffd\"") == 0);
        CHECK(an_utf8_valid_len("ab\xC3\xA9", 4) == 4 && an_utf8_valid_len("ab\xC3\xA9", 3) == 2);
        an_sb_free(&sb);
        an_jdoc_free(d);
    }
    /* a buffer that ran out of memory once works again after a clear */
    {
        an_sb sb;
        an_sb_init(&sb);
        an_sb_puts(&sb, "x");
        sb.oom = 1;
        an_sb_puts(&sb, "dropped");
        CHECK(sb.len == 1);
        an_sb_clear(&sb);
        an_sb_puts(&sb, "back");
        CHECK(!sb.oom && strcmp(sb.buf, "back") == 0);
        an_sb_free(&sb);
    }
    /* an_strlcpy truncates and reports it */
    {
        char b[4];
        CHECK(an_strlcpy(b, "abc", sizeof(b)) == 0 && strcmp(b, "abc") == 0);
        CHECK(an_strlcpy(b, "abcd", sizeof(b)) == 1 && strcmp(b, "abc") == 0);
    }
    return t_report("json");
}
