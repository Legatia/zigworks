#include "pairs.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ROOM 16384 /* tokens a line can have before it is only said that they are too many */

/* A text that is there and not empty. */
static const char *text_of(const an_json *v)
{
    return v && v->type == AN_J_STR && v->u.str.len > 0 ? v->u.str.s : NULL;
}

/* Only the keys listed, with a space around each, and none twice. */
int an_json_keys_ok(const an_json *obj, const char *allowed, char *err, size_t errlen)
{
    for (size_t i = 0; i < obj->u.obj.n; i++) {
        const char *k = obj->u.obj.keys[i];
        char wanted[24];
        int twice = 0;
        for (size_t j = 0; j < i; j++) twice |= strcmp(k, obj->u.obj.keys[j]) == 0;
        int fits = snprintf(wanted, sizeof(wanted), " %s ", k) < (int)sizeof(wanted) && !strchr(k, ' ');
        if (fits && !twice && strstr(allowed, wanted)) continue;
        an_sb s;
        an_sb_init(&s);
        an_sb_json_str(&s, k);
        snprintf(err, errlen, "%.80s %s; known are%s", s.buf ? s.buf : "a key", twice ? "is there twice" : "is not known here", allowed);
        an_sb_free(&s);
        return 0;
    }
    return 1;
}

static int messages(const an_json *list, an_turn *turns, char *err, size_t errlen)
{
    int n = 0;
    if (list->type != AN_J_ARR || list->u.arr.n < 2 || list->u.arr.n > AN_PAIR_TURNS) {
        snprintf(err, errlen, "\"messages\" has to be a list of 2 to %d", AN_PAIR_TURNS);
        return -1;
    }
    for (size_t i = 0; i < list->u.arr.n; i++) {
        const an_json *m = list->u.arr.items[i];
        if (m->type != AN_J_OBJ) {
            an_strlcpy(err, "a message has to be {\"role\": ..., \"content\": ...}", errlen);
            return -1;
        }
        if (!an_json_keys_ok(m, " role content ", err, errlen)) return -1;
        const char *role = an_json_str(an_json_get(m, "role"), ""), *text = text_of(an_json_get(m, "content"));
        int talk = n - (n > 0 && strcmp(turns[0].role, "system") == 0); /* turns so far, without that one */
        if (!text) {
            an_strlcpy(err, "a message without \"content\"", errlen);
            return -1;
        }
        if (!(i == 0 && strcmp(role, "system") == 0) && strcmp(role, talk % 2 ? "assistant" : "user") != 0) {
            an_strlcpy(err, "the roles have to be \"system\" if wanted, then \"user\" and \"assistant\" in turn", errlen);
            return -1;
        }
        turns[n].role = role;
        turns[n++].text = text;
    }
    if (strcmp(turns[n - 1].role, "assistant") == 0) return n;
    an_strlcpy(err, "the last message has to be the assistant's, as that is what is learned", errlen);
    return -1;
}

int an_pairs_line(const char *line, size_t len, an_turn turns[AN_PAIR_TURNS], an_jdoc **doc, char *err, size_t errlen)
{
    int n = 0;
    *doc = an_json_parse(line, len, err, errlen);
    if (!*doc) return -1;
    const an_json *root = an_jdoc_root(*doc), *list;
    if (root->type != AN_J_OBJ) {
        an_strlcpy(err, "a line has to be {\"question\": ..., \"answer\": ...}", errlen);
        goto bad;
    }
    if (an_json_get(root, "picture") && !text_of(an_json_get(root, "picture"))) {
        an_strlcpy(err, "\"picture\" has to be the name of a file", errlen);
        goto bad;
    }
    if (an_json_get(root, "prompt") || an_json_get(root, "completion")) { /* a text as it stands */
        static const char *const PART[2] = {"prompt", "completion"}, *const AS[2] = {AN_ROLE_GIVEN, AN_ROLE_WANTED};
        if (!an_json_keys_ok(root, " prompt completion ", err, errlen)) goto bad;
        for (int i = 0; i < 2; i++) {
            turns[i].role = AS[i];
            turns[i].text = text_of(an_json_get(root, PART[i]));
            if (turns[i].text) continue;
            snprintf(err, errlen, "\"%s\" has to be a text that is not empty", PART[i]);
            goto bad;
        }
        return 2;
    }
    if ((list = an_json_get(root, "messages")) != NULL) {
        if (!an_json_keys_ok(root, " messages picture ", err, errlen) || (n = messages(list, turns, err, errlen)) < 0) goto bad;
        return n;
    }
    if (!an_json_keys_ok(root, " question answer system picture ", err, errlen)) goto bad;
    static const char *const KEY[3] = {"system", "question", "answer"}, *const ROLE[3] = {"system", "user", "assistant"};
    for (int i = 0; i < 3; i++) {
        const an_json *v = an_json_get(root, KEY[i]);
        if (!v && i == 0) continue;
        turns[n].role = ROLE[i];
        turns[n].text = text_of(v);
        if (!turns[n++].text) {
            snprintf(err, errlen, "\"%s\" has to be a text that is not empty", KEY[i]);
            goto bad;
        }
    }
    return n;
bad:
    an_jdoc_free(*doc);
    *doc = NULL;
    return -1;
}

const char *an_pairs_picture(const an_jdoc *doc)
{
    const an_json *root = doc ? an_jdoc_root(doc) : NULL;
    return root && root->type == AN_J_OBJ ? text_of(an_json_get(root, "picture")) : NULL;
}

void an_pairs_free(an_pairs *p)
{
    free(p->tokens);
    free(p->learn);
    free(p->start);
    free(p->line);
    free(p->len);
    free(p->number);
    memset(p, 0, sizeof(*p));
}

/* Makes room for one more pair of up to n tokens. */
static int grow(an_pairs *p, int n, int *max_pairs, int *max_tokens)
{
    int used = p->start ? p->start[p->n] : 0;
    if (p->n + 1 >= *max_pairs) {
        int max = *max_pairs ? 2 * *max_pairs : 256;
        int **list[4] = {&p->start, &p->line, &p->len, &p->number};
        for (int i = 0; i < 4; i++) {
            int *v = (int *)realloc(*list[i], (size_t)max * sizeof(int));
            if (!v) return -1;
            *list[i] = v;
        }
        if (!*max_pairs) p->start[0] = 0;
        *max_pairs = max;
    }
    if (used > INT32_MAX / 4 - n) return -1;
    if (used + n > *max_tokens) {
        int max = 2 * (used + n);
        int32_t *t = (int32_t *)realloc(p->tokens, (size_t)max * sizeof(*t));
        if (t) p->tokens = t;
        int8_t *l = (int8_t *)realloc(p->learn, (size_t)max);
        if (l) p->learn = l;
        if (!t || !l) return -1;
        *max_tokens = max;
    }
    return 0;
}

int an_pairs_read(const char *text, size_t len, int piece, an_pairs_chat chat, void *model, an_pairs *out, char *err,
                  size_t errlen)
{
    int max_pairs = 0, max_tokens = 0, number = 0;
    char why[300] = "";
    memset(out, 0, sizeof(*out));
    size_t at = len >= 3 && memcmp(text, "\xEF\xBB\xBF", 3) == 0 ? 3 : 0; /* some editors put this first */
    while (at < len) {
        const char *line = text + at, *nl = (const char *)memchr(line, '\n', len - at);
        size_t n = nl ? (size_t)(nl - line) : len - at, i = 0;
        an_turn turns[AN_PAIR_TURNS];
        an_jdoc *doc = NULL;
        at += n + 1;
        number++;
        while (i < n && (line[i] == ' ' || line[i] == '\t' || line[i] == '\r')) i++;
        if (i == n) continue; /* an empty line */
        int k = an_pairs_line(line, n, turns, &doc, why, sizeof(why)), used = 0;
        if (k > 0 && grow(out, ROOM, &max_pairs, &max_tokens) != 0) {
            an_strlcpy(why, "out of memory", sizeof(why));
            k = -1;
        }
        if (k > 0) {
            int first = out->start[out->n];
            used = chat(model, turns, k, an_pairs_picture(doc), out->tokens + first, out->learn + first, ROOM, why, sizeof(why));
            if (used > piece)
                snprintf(why, sizeof(why), "this pair has %d tokens, and a step takes %d; --ctx %d would do", used, piece, (used + 255) / 256 * 256);
        }
        an_jdoc_free(doc);
        if (k < 0 || used < 1 || used > piece) {
            if (err && errlen) snprintf(err, errlen, "line %d: %s", number, why);
            an_pairs_free(out);
            return -1;
        }
        out->line[out->n] = (int)(line - text);
        out->len[out->n] = (int)n;
        out->number[out->n] = number;
        out->n++;
        out->start[out->n] = out->start[out->n - 1] + used;
    }
    if (out->n > 0) return 0;
    if (err && errlen) an_strlcpy(err, "there are no pairs in it", errlen);
    return -1;
}
