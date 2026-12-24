/* A voice for a speech model that is a language model. See voice.h.
 *
 * The layout of a line is that of get_training_prompt in the library
 * (outetts, version/v3/prompt_processor.py, read in December 2026), and the
 * evening out of the text that of its text_normalizations, rule for rule and
 * in its order. */
#include "voice.h"

#include "files.h"
#include "pictures.h"
#include "sound.h"

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int vfail(char *err, size_t errlen, const char *fmt, const char *a)
{
    if (err && errlen) snprintf(err, errlen, fmt, a);
    return -1;
}

/* ---------- the text ---------------------------------------------------- */

typedef struct {
    uint32_t *c;
    size_t n;
} letters;

static int is_space(uint32_t c) { return c == ' ' || c == 0x1680 || c == 0x2028 || c == 0x2029; }
static int is_stop(uint32_t c) { return c == ',' || c == '.' || c == '?' || c == '!' || c == ':' || c == ';'; }

/* A letter or a digit, as far as that can be said without the tables of all
 * scripts: beyond ASCII, everything but signs and symbols that have a block
 * of their own. */
static int is_word(uint32_t c)
{
    if (c < 0x80) return (c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_';
    if (c < 0xC0) return c == 0xAA || c == 0xB5 || c == 0xBA;
    if (c == 0xD7 || c == 0xF7) return 0;
    if ((c >= 0x300 && c <= 0x36F) || (c >= 0x2000 && c <= 0x2BFF) || (c >= 0x3000 && c <= 0x303F) || (c >= 0xFE30 && c <= 0xFE4F) || c >= 0x1F000) return 0;
    return !is_space(c);
}

static size_t spaces(const letters *a, size_t i)
{
    while (i < a->n && is_space(a->c[i])) i++;
    return i;
}

/* One pass over a into b: step(a, i, b) writes what stands for the letters
 * from i on and returns how many of a it took, at least one. */
typedef size_t (*pass_fn)(const letters *a, size_t i, letters *b);

/* The part of NFKC that is done: other spaces are a space, full-width letters
 * and signs are the plain ones, and a few signs that stand for several
 * letters are those letters. None of them makes more letters than the sign
 * has bytes. */
static size_t p_first(const letters *a, size_t i, letters *b)
{
    static const struct {
        uint32_t c;
        const char *as;
    } MANY[] = {{0x2026, "..."}, {0x2025, ".."}, {0x2024, "."},  {0xFB00, "ff"}, {0xFB01, "fi"}, {0xFB02, "fl"}, {0xFB03, "ffi"}, {0xFB04, "ffl"},
                {0x2122, "TM"},  {0x2116, "No"}, {0xB2, "2"},    {0xB3, "3"},    {0xB9, "1"},    {0xAA, "a"},    {0xBA, "o"},     {0x17F, "s"}};
    uint32_t c = a->c[i];
    if (c == 0xA0 || (c >= 0x2000 && c <= 0x200A) || c == 0x202F || c == 0x205F || c == 0x3000) c = ' ';
    else if (c >= 0xFF01 && c <= 0xFF5E) c = c - 0xFF01 + 0x21;
    else if (c == 0x2011) c = 0x2010; /* a hyphen that does not break is a hyphen */
    for (size_t k = 0; k < sizeof(MANY) / sizeof(MANY[0]); k++) {
        if (c != MANY[k].c) continue;
        for (const char *p = MANY[k].as; *p; p++) b->c[b->n++] = (uint32_t)*p;
        return 1;
    }
    if (c == 0xB4) b->c[b->n++] = ' ', c = 0x301; /* an accent standing alone is a space and the accent */
    b->c[b->n++] = c;
    return 1;
}

static size_t run_of(const letters *a, size_t i, uint32_t c)
{
    size_t j = i;
    while (j < a->n && a->c[j] == c) j++;
    return j - i;
}

static size_t p_dots(const letters *a, size_t i, letters *b)
{
    size_t k = a->c[i] == '.' ? run_of(a, i, '.') : 1;
    if (k >= 2) b->c[b->n++] = '.', b->c[b->n++] = '.', b->c[b->n++] = '.';
    else b->c[b->n++] = a->c[i];
    return k;
}

static size_t p_signs(const letters *a, size_t i, letters *b)
{
    uint32_t c = a->c[i];
    if (c == 0x201C || c == 0x201D || c == 0x201E || c == 0x201F || c == 0xAB || c == 0xBB) c = '"';
    else if (c == 0x2018 || c == 0x2019 || c == 0x201B || c == '<' || c == '>' || c == '`') c = '\'';
    else if (c == 0x2013 || c == 0x2014 || c == 0x2015 || c == 0x2212 || c == 0x2010) c = '-';
    b->c[b->n++] = c;
    return 1;
}

static size_t p_dashes(const letters *a, size_t i, letters *b)
{
    b->c[b->n++] = a->c[i];
    return a->c[i] == '-' ? run_of(a, i, '-') : 1;
}

static size_t p_unseen(const letters *a, size_t i, letters *b)
{
    uint32_t c = a->c[i];
    if (!(c <= 0x1F || (c >= 0x7F && c <= 0x9F) || c == 0xAD || (c >= 0x200B && c <= 0x200D) || c == 0xFEFF)) b->c[b->n++] = c;
    return 1;
}

static size_t p_one_space(const letters *a, size_t i, letters *b)
{
    if (!is_space(a->c[i])) {
        b->c[b->n++] = a->c[i];
        return 1;
    }
    b->c[b->n++] = ' ';
    return spaces(a, i) - i;
}

static size_t p_before_stop(const letters *a, size_t i, letters *b) /* \s+([,.?!:;]) */
{
    size_t j = spaces(a, i);
    if (j > i && j < a->n && is_stop(a->c[j])) return j - i;
    b->c[b->n++] = a->c[i];
    return 1;
}

static size_t p_after_stop(const letters *a, size_t i, letters *b) /* ([,.?!:;])(?=[^\s,.?!:;]) */
{
    b->c[b->n++] = a->c[i];
    if (is_stop(a->c[i]) && i + 1 < a->n && !is_space(a->c[i + 1]) && !is_stop(a->c[i + 1])) b->c[b->n++] = ' ';
    return 1;
}

static size_t p_apostrophe_word(const letters *a, size_t i, letters *b) /* (\w)\s+'\s*(\w) */
{
    size_t j = spaces(a, i + 1), k = j < a->n && a->c[j] == '\'' ? spaces(a, j + 1) : 0;
    b->c[b->n++] = a->c[i];
    if (!is_word(a->c[i]) || j == i + 1 || !k || k == a->n || !is_word(a->c[k])) return 1;
    b->c[b->n++] = '\'', b->c[b->n++] = a->c[k];
    return k + 1 - i;
}

static size_t p_apostrophe_end(const letters *a, size_t i, letters *b) /* (\w)\s+'\s*([,.?!:;\s]|$) */
{
    size_t j = spaces(a, i + 1);
    b->c[b->n++] = a->c[i];
    if (!is_word(a->c[i]) || j == i + 1 || j == a->n || a->c[j] != '\'') return 1;
    /* as many spaces as leave one of the things that may follow: all of them before a stop or the end, else all but one */
    size_t k = spaces(a, j + 1);
    if (k < a->n && !is_stop(a->c[k])) {
        if (k == j + 1) return 1; /* nothing of what may follow */
        k--;
    }
    b->c[b->n++] = '\'';
    if (k < a->n) b->c[b->n++] = a->c[k];
    return (k < a->n ? k + 1 : k) - i;
}

static size_t p_apostrophe_short(const letters *a, size_t i, letters *b) /* (\w)\s*'\s*([tsdmren])\b, any case */
{
    size_t j = spaces(a, i + 1), k = j < a->n && a->c[j] == '\'' ? spaces(a, j + 1) : 0;
    b->c[b->n++] = a->c[i];
    if (!is_word(a->c[i]) || !k || k == a->n) return 1;
    uint32_t c = a->c[k] | 0x20;
    if (a->c[k] >= 0x80 || !(c == 't' || c == 's' || c == 'd' || c == 'm' || c == 'r' || c == 'e' || c == 'n')) return 1;
    if (k + 1 < a->n && is_word(a->c[k + 1])) return 1;
    b->c[b->n++] = '\'', b->c[b->n++] = a->c[k];
    return k + 1 - i;
}

static size_t p_twice(const letters *a, size_t i, letters *b) /* ([?!])\1+ */
{
    b->c[b->n++] = a->c[i];
    return a->c[i] == '?' || a->c[i] == '!' ? run_of(a, i, a->c[i]) : 1;
}

static size_t p_quotes(const letters *a, size_t i, letters *b)
{
    if (a->c[i] != '"') b->c[b->n++] = a->c[i];
    return 1;
}

void an_voice_text(const char *text, an_sb *out)
{
    static const pass_fn PASSES[] = {p_first,      p_dots,           p_signs,          p_dashes,           p_unseen, p_one_space, p_before_stop,
                                     p_after_stop, p_apostrophe_word, p_apostrophe_end, p_apostrophe_short, p_twice,  p_one_space, p_quotes};
    size_t len = text ? strlen(text) : 0, room = 3 * len + 8;
    letters a = {(uint32_t *)malloc(room * sizeof(uint32_t)), 0}, b = {(uint32_t *)malloc(room * sizeof(uint32_t)), 0};
    if (!a.c || !b.c || !len) {
        if (len) out->oom = 1;
        free(a.c), free(b.c);
        return;
    }
    for (size_t i = 0; i < len;) { /* a text in UTF-8; what is none is the sign for that, U+FFFD */
        unsigned char c = (unsigned char)text[i];
        int more = c >= 0xF8 ? -1 : c >= 0xF0 ? 3 : c >= 0xE0 ? 2 : c >= 0xC0 ? 1 : c >= 0x80 ? -1 : 0;
        uint32_t cp = more == 3 ? c & 7u : more == 2 ? c & 15u : more == 1 ? c & 31u : c;
        for (int k = 1; k <= more; k++) {
            if (i + (size_t)k >= len || ((unsigned char)text[i + (size_t)k] & 0xC0) != 0x80) more = -1;
            else cp = cp << 6 | ((unsigned char)text[i + (size_t)k] & 63u);
        }
        a.c[a.n++] = more < 0 ? 0xFFFD : cp;
        i += more < 0 ? 1 : (size_t)more + 1;
    }
    /* Room: the first pass makes no more letters than the text has bytes, and
     * only one pass after it adds any: a space after a stop, so at most twice
     * as many. */
    for (size_t p = 0; p < sizeof(PASSES) / sizeof(PASSES[0]); p++) {
        b.n = 0;
        for (size_t i = 0; i < a.n;) i += PASSES[p](&a, i, &b);
        letters t = a;
        a = b, b = t;
    }
    size_t from = 0, to = a.n;
    while (from < to && is_space(a.c[from])) from++;
    while (to > from && is_space(a.c[to - 1])) to--;
    for (size_t i = from; i < to; i++) {
        uint32_t c = a.c[i];
        char u[5] = {0};
        if (c < 0x80) u[0] = (char)c;
        else if (c < 0x800) u[0] = (char)(0xC0 | c >> 6), u[1] = (char)(0x80 | (c & 63));
        else if (c < 0x10000) u[0] = (char)(0xE0 | c >> 12), u[1] = (char)(0x80 | (c >> 6 & 63)), u[2] = (char)(0x80 | (c & 63));
        else u[0] = (char)(0xF0 | c >> 18), u[1] = (char)(0x80 | (c >> 12 & 63)), u[2] = (char)(0x80 | (c >> 6 & 63)), u[3] = (char)(0x80 | (c & 63));
        an_sb_printf(out, "%s", u);
    }
    free(a.c), free(b.c);
}

/* ---------- a profile --------------------------------------------------- */

/* A whole number from 0 to below most, or -1. */
static int whole(const an_json *v, int most)
{
    if (!v || v->type != AN_J_NUM) return -1;
    double d = an_json_num(v, -1);
    return d >= 0 && d < most && d == floor(d) ? (int)d : -1;
}

/* <|energy_E|><|spectral_centroid_S|><|pitch_P|>; one that is not said is 0, as in the library. */
static int levels(const an_json *f, an_sb *s, an_voice_stats *st)
{
    static const char *const KEY[3] = {"energy", "spectral_centroid", "pitch"};
    unsigned char *const used[3] = {st->energy, st->centroid, st->pitch};
    if (!f || f->type != AN_J_OBJ) return -1;
    for (int k = 0; k < 3; k++) {
        const an_json *v = an_json_get(f, KEY[k]);
        int level = v ? whole(v, AN_VOICE_LEVELS) : 0;
        if (level < 0) return -1;
        used[k][level] = 1;
        an_sb_printf(s, "<|%s_%d|>", KEY[k], level);
    }
    return 0;
}

/* The words of a profile, a line each: what the word is, how long it takes,
 * how it sounds and its sound tokens. With stop, the last word gets a full
 * stop. Returns NULL, or what is wrong with them. */
static const char *word_lines(const an_json *words, an_sb *s, an_voice_stats *mine, size_t *frames, int stop)
{
    for (size_t w = 0; w < words->u.arr.n; w++) {
        const an_json *o = words->u.arr.items[w];
        const an_json *word = o->type == AN_J_OBJ ? an_json_get(o, "word") : NULL, *c1 = word ? an_json_get(o, "c1") : NULL, *c2 = c1 ? an_json_get(o, "c2") : NULL;
        double seconds = c2 ? an_json_num(an_json_get(o, "duration"), -1) : -1;
        int hundredths = seconds >= 0 && seconds < AN_VOICE_TIMES / 100.0 ? (int)(seconds * 100 + 0.5) : -1;
        if (!word || word->type != AN_J_STR || word->u.str.len == 0 || strstr(word->u.str.s, "<|") || strchr(word->u.str.s, '\n') || !c2 || c1->type != AN_J_ARR ||
            c2->type != AN_J_ARR || c1->u.arr.n < 1 || c1->u.arr.n != c2->u.arr.n || hundredths < 0 || hundredths >= AN_VOICE_TIMES)
            return "one of its \"words\" is not a word, how long it takes, and as many \"c1\" as \"c2\"";
        mine->time[hundredths] = 1;
        an_sb_printf(s, "%s<|word_start|>%s%s<|features|><|t_%d.%02d|>", w ? "\n" : "", word->u.str.s, stop && w + 1 == words->u.arr.n ? "." : "",
                     hundredths / 100, hundredths % 100);
        if (levels(an_json_get(o, "features"), s, mine) != 0) return "the \"features\" of one of its words are not three numbers from 0 to 100";
        an_sb_printf(s, "<|code|>");
        for (size_t i = 0; i < c1->u.arr.n; i++) {
            int a = whole(c1->u.arr.items[i], AN_VOICE_CODES), b = whole(c2->u.arr.items[i], AN_VOICE_CODES);
            if (a < 0 || b < 0) return "one of its sound tokens is not a number from 0 to 1024";
            mine->c1[a] = mine->c2[b] = 1;
            an_sb_printf(s, "<|c1_%d|><|c2_%d|>", a, b);
        }
        an_sb_printf(s, "<|word_end|>");
        *frames += c1->u.arr.n;
    }
    return NULL;
}

int an_voice_line(const char *json, size_t len, an_sb *out, an_voice_stats *st, char *err, size_t errlen)
{
    char why[200] = "";
    an_jdoc *doc = an_json_parse(json, len, why, sizeof(why));
    const an_json *root = doc ? an_jdoc_root(doc) : NULL;
    an_voice_stats mine = *st;
    an_sb given, wanted;
    size_t frames = 0;
    if (!doc) return vfail(err, errlen, "%s", why);
    an_sb_init(&given), an_sb_init(&wanted);
    const an_json *text = root->type == AN_J_OBJ ? an_json_get(root, "text") : NULL, *words = text ? an_json_get(root, "words") : NULL;
    const an_json *version = words ? an_json_get(root, "interface_version") : NULL;
    const char *bad = NULL;
    if (!text || text->type != AN_J_STR || !words || words->type != AN_J_ARR || words->u.arr.n < 1)
        bad = "it is not a speaker profile: \"text\" and \"words\" are what one has";
    else if (!version || whole(version, 1000) != AN_VOICE_VERSION) bad = "it is not a speaker profile of the kind OuteTTS 1.0 has: \"interface_version\" is not 3";
    else {
        an_sb_printf(&given, "<|im_start|>\n<|text_start|>");
        size_t before = given.len;
        an_voice_text(text->u.str.s, &given);
        if (given.len == before) bad = "its \"text\" is empty";
        an_sb_printf(&given, "<|text_end|>\n<|audio_start|>\n");
        an_sb_printf(&wanted, "<|global_features_start|>");
        if (!bad && levels(an_json_get(root, "global_features"), &wanted, &mine) != 0) bad = "its \"global_features\" are not three numbers from 0 to 100";
        an_sb_printf(&wanted, "<|global_features_end|>\n");
    }
    if (!bad) bad = word_lines(words, &wanted, &mine, &frames, 0);
    if (!bad) {
        an_sb_printf(&wanted, "\n<|audio_end|>\n<|im_end|>\n");
        if (given.oom || wanted.oom || !given.buf || !wanted.buf) bad = "out of memory";
    }
    if (!bad) {
        size_t before = out->len;
        an_sb_printf(out, "{\"prompt\": ");
        an_sb_json_str(out, given.buf);
        an_sb_printf(out, ", \"completion\": ");
        an_sb_json_str(out, wanted.buf);
        an_sb_printf(out, "}\n");
        if (out->oom) {
            out->len = before;
            bad = "out of memory";
        }
    }
    if (!bad) {
        mine.profiles++;
        mine.words += (int)words->u.arr.n;
        mine.seconds += (double)frames / AN_VOICE_PER_SECOND;
        *st = mine;
    }
    an_sb_free(&given), an_sb_free(&wanted);
    an_jdoc_free(doc);
    return bad ? vfail(err, errlen, "%s", bad) : 0;
}

static int ends_in_json(const char *name)
{
    size_t n = strlen(name);
    return n > 5 && name[n - 5] == '.' && (name[n - 4] | 0x20) == 'j' && (name[n - 3] | 0x20) == 's' && (name[n - 2] | 0x20) == 'o' && (name[n - 1] | 0x20) == 'n';
}

int an_voice_lines(const char *dir, an_sb *out, an_voice_stats *st, char *err, size_t errlen)
{
    char **names = NULL, path[AN_FS_PATH_MAX], why[300];
    int n = an_folder_list(dir, 0, &names, err, errlen), rc = 0, found = 0;
    if (n < 0) return -1;
    for (int i = 0; i < n && rc == 0; i++) {
        size_t len = 0;
        if (!ends_in_json(names[i])) continue;
        found++;
        if (snprintf(path, sizeof(path), "%s/%s", dir, names[i]) >= (int)sizeof(path)) {
            rc = vfail(err, errlen, "%s: a name that is too long", dir);
            break;
        }
        char *json = (char *)an_read_whole(path, AN_JSON_MAX_BYTES, &len, err, errlen);
        if (!json) rc = -1;
        else if (an_voice_line(json, len, out, st, why, sizeof(why)) != 0) {
            if (err && errlen) snprintf(err, errlen, "%s: %s", path, why);
            rc = -1;
        }
        free(json);
    }
    an_names_free(names, n);
    if (rc == 0 && !found) rc = vfail(err, errlen, "%s holds no speaker profiles (files that end in .json)", dir);
    return rc;
}

/* ---------- the marks --------------------------------------------------- */

int an_voice_marks(int (*one)(void *model, const char *mark), void *model, const an_voice_stats *st, char *err, size_t errlen)
{
    static const char *const ALWAYS[] = {"<|im_start|>",   "<|im_end|>",   "<|text_start|>", "<|text_end|>", "<|audio_start|>",          "<|audio_end|>",
                                         "<|word_start|>", "<|word_end|>", "<|features|>",   "<|code|>",     "<|global_features_start|>", "<|global_features_end|>"};
    static const char *const RANGE[5] = {"<|c1_%d|>", "<|c2_%d|>", "<|energy_%d|>", "<|spectral_centroid_%d|>", "<|pitch_%d|>"};
    const unsigned char *const used[5] = {st->c1, st->c2, st->energy, st->centroid, st->pitch};
    const int most[5] = {AN_VOICE_CODES, AN_VOICE_CODES, AN_VOICE_LEVELS, AN_VOICE_LEVELS, AN_VOICE_LEVELS};
    char mark[64];
    const char *lacks = NULL;
    if (!one || !st) return vfail(err, errlen, "%s", "a model is needed");
    for (size_t i = 0; !lacks && i < sizeof(ALWAYS) / sizeof(ALWAYS[0]); i++)
        if (one(model, ALWAYS[i]) < 0) lacks = ALWAYS[i];
    for (int r = 0; !lacks && r < 5; r++)
        for (int v = 0; !lacks && v < most[r]; v++)
            if (used[r][v] && (snprintf(mark, sizeof(mark), RANGE[r], v), one(model, mark)) < 0) lacks = mark;
    for (int t = 0; !lacks && t < AN_VOICE_TIMES; t++) {
        if (!st->time[t] || (snprintf(mark, sizeof(mark), "<|t_%d.%02d|>", t / 100, t % 100), one(model, mark)) >= 0) continue;
        /* A model has marks for words up to some length (OuteTTS 1.0: 10 seconds). Where they end below
         * this word, that is what to say; a single mark missing among others is a model of another kind. */
        char other[64], why[200];
        int above = 0, top = t - 1;
        while (top >= 0 && (snprintf(other, sizeof(other), "<|t_%d.%02d|>", top / 100, top % 100), one(model, other)) < 0) top--;
        for (int u = t + 1; top >= 0 && !above && u < AN_VOICE_TIMES; u++)
            above = (snprintf(other, sizeof(other), "<|t_%d.%02d|>", u / 100, u % 100), one(model, other)) >= 0;
        if (top < 0 || above) {
            lacks = mark;
            break;
        }
        snprintf(why, sizeof(why), "a word in these profiles takes %d.%02d s, and the model's marks for how long a word takes end at %d.%02d s", t / 100,
                 t % 100, top / 100, top % 100);
        return vfail(err, errlen, "%s: such a word is a pause, or a mistake in the profile", why);
    }
    return lacks ? vfail(err, errlen, "the model does not have %s as one of its tokens: it is not a speech model that takes these profiles (OuteTTS 1.0 is)", lacks) : 0;
}

/* ---------- a profile out of a recording -------------------------------- */

static int counts(char c) { return (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (unsigned char)c >= 0x80; }

/* The same letters and digits, whatever stands between them and whatever the case of a to z. */
static int same_letters(const char *a, size_t an, const char *b, size_t bn)
{
    size_t i = 0, j = 0;
    for (;;) {
        while (i < an && !counts(a[i])) i++;
        while (j < bn && !counts(b[j])) j++;
        if (i == an || j == bn) return i == an && j == bn;
        char x = a[i++], y = b[j++];
        if (x >= 'A' && x <= 'Z') x = (char)(x - 'A' + 'a');
        if (y >= 'A' && y <= 'Z') y = (char)(y - 'A' + 'a');
        if (x != y) return 0;
    }
}

/* Seconds, written with digits and at most one point. */
static int seconds_of(const char *p, size_t n, double *v)
{
    char buf[32], *end = NULL;
    if (n == 0 || n >= sizeof(buf)) return -1;
    for (size_t i = 0; i < n; i++)
        if (!((p[i] >= '0' && p[i] <= '9') || p[i] == '.')) return -1;
    memcpy(buf, p, n);
    buf[n] = '\0';
    *v = strtod(buf, &end);
    return end && end != buf && *end == '\0' && *v < 1e6 ? 0 : -1;
}

int an_voice_words(const char *file, size_t len, const float *sound, size_t samples, long rate, an_sb *text, an_voice_word **words, int *n, char *err,
                   size_t errlen)
{
    const char *p = file, *end = file + len, *eol;
    an_voice_word *w = NULL;
    size_t count = 0, lines = 0;
    char why[400] = "";
    an_sb given;
    *words = NULL, *n = 0;
    if (rate < 1 || text->len != 0) return vfail(err, errlen, "%s", "the words of a recording are asked for in a way that cannot be");
    if (len >= 3 && memcmp(p, "\xEF\xBB\xBF", 3) == 0) p += 3;
    eol = memchr(p, '\n', (size_t)(end - p));
    if (!eol) eol = end;
    char *first = (char *)malloc((size_t)(eol - p) + 1);
    if (!first) return vfail(err, errlen, "%s", "out of memory");
    memcpy(first, p, (size_t)(eol - p));
    first[eol - p] = '\0';
    an_voice_text(first, text);
    free(first);
    if (text->oom || (text->len && !text->buf)) return vfail(err, errlen, "%s", "out of memory");
    if (text->len == 0) return vfail(err, errlen, "%s", "its first line is empty: that is where what is said stands");
    for (size_t i = 0; i < text->len; i++)
        if (text->buf[i] != ' ' && (i == 0 || text->buf[i - 1] == ' ')) count++;
    w = (an_voice_word *)calloc(count ? count : 1, sizeof(*w));
    if (!w || count > 100000) {
        free(w);
        return vfail(err, errlen, "%s", w ? "its text has more than 100000 words" : "out of memory");
    }
    for (size_t i = 0, k = 0; i < text->len; i++) {
        if (text->buf[i] == ' ') continue;
        if (i == 0 || text->buf[i - 1] == ' ') w[k++].at = i;
        w[k - 1].len++;
    }
    an_sb_init(&given);
    p = eol < end ? eol + 1 : end;
    for (size_t line = 2; p < end && !why[0]; line++, p = eol < end ? eol + 1 : end) {
        const char *f[4];
        size_t fl[4], nf = 0;
        eol = memchr(p, '\n', (size_t)(end - p));
        if (!eol) eol = end;
        for (const char *q = p; q < eol;) {
            while (q < eol && (*q == ' ' || *q == '\t' || *q == '\r')) q++;
            const char *from = q;
            while (q < eol && !(*q == ' ' || *q == '\t' || *q == '\r')) q++;
            if (q > from && nf < 4) f[nf] = from, fl[nf++] = (size_t)(q - from);
        }
        if (nf == 0) continue;
        if (lines++ >= count) continue; /* more lines than words: said below, with how many */
        an_voice_word *x = &w[lines - 1];
        x->end = -1;
        if (nf < 2 || nf > 3 || seconds_of(f[0], fl[0], &x->start) != 0 || (nf == 3 && seconds_of(f[1], fl[1], &x->end) != 0)) {
            snprintf(why, sizeof(why), "its line %zu is not START WORD or START END WORD, with the times in seconds, as 1.25", line);
            break;
        }
        /* the word, evened out as the text was */
        char *word = (char *)malloc(fl[nf - 1] + 1);
        given.len = 0;
        if (word) {
            memcpy(word, f[nf - 1], fl[nf - 1]);
            word[fl[nf - 1]] = '\0';
            an_voice_text(word, &given);
            free(word);
        }
        if (!word || given.oom) snprintf(why, sizeof(why), "out of memory");
        else if (!same_letters(given.buf ? given.buf : "", given.len, text->buf + x->at, x->len))
            snprintf(why, sizeof(why), "its line %zu is the time of \"%.60s\", and word %zu of its text is \"%.*s\"", line, given.buf ? given.buf : "", lines,
                     (int)(x->len < 60 ? x->len : 60), text->buf + x->at);
        else if (x->end >= 0 && x->end < x->start) snprintf(why, sizeof(why), "its line %zu ends before it starts", line);
        else if (lines > 1 && x->start < x[-1].start) snprintf(why, sizeof(why), "its line %zu starts before the word in front of it", line);
        else if (x->start * (double)rate >= (double)samples)
            snprintf(why, sizeof(why), "its line %zu starts at %.2f s, and the recording is %.2f s long", line, x->start, (double)samples / (double)rate);
    }
    an_sb_free(&given);
    if (!why[0] && lines == 0) snprintf(why, sizeof(why), "it says what is said and not when: after the first line, a line for each word, as START WORD with the start in seconds");
    else if (!why[0] && lines != count) snprintf(why, sizeof(why), "it has times for %zu words, and its text has %zu", lines, count);
    if (why[0]) {
        free(w);
        return vfail(err, errlen, "%s", why);
    }
    /* where the sound ends, for a last word that does not say */
    size_t loud = samples;
    while (loud > 0 && !(fabsf(sound[loud - 1]) > 0.02f)) loud--;
    size_t last = (loud ? loud - 1 : samples) + (size_t)(0.03 * (double)rate);
    if (last > samples) last = samples;
    for (size_t i = 0; i < count; i++) {
        if (w[i].end < 0) w[i].end = i + 1 < count ? w[i + 1].start : (double)last / (double)rate;
        if (w[i].end < w[i].start + 0.02) w[i].end = w[i].start + 0.02;
    }
    *words = w, *n = (int)count;
    return 0;
}

int an_voice_profile(const char *text, const an_voice_word *words, int n, const int *codes, int steps, double per_second, const float *sound, size_t samples,
                     long rate, an_sb *out, char *err, size_t errlen)
{
    char why[300] = "";
    an_sb s;
    long start = 0;
    int e = 0, c = 0, p = 0;
    if (n < 1 || steps < 1 || rate < 1 || !(per_second > 0)) return vfail(err, errlen, "%s", n < 1 ? "it has no words" : "it has no sound");
    an_sb_init(&s);
    an_sb_printf(&s, "{\"text\": ");
    an_sb_json_str(&s, text);
    an_sb_printf(&s, ", \"words\": [");
    for (int i = 0; i < n && !why[0]; i++) {
        const an_voice_word *w = &words[i];
        double to_step = w->end * per_second, from_sample = w->start * (double)rate, to_sample = w->end * (double)rate;
        long end = to_step < (double)steps ? (long)to_step : steps;
        size_t a = from_sample < (double)samples ? (size_t)from_sample : samples, b = to_sample < (double)samples ? (size_t)to_sample : samples;
        char *word = (char *)malloc(w->len + 1);
        if (i == 0) {
            double first = floor(w->start * per_second) - 20;
            start = first < 0 ? 0 : first < (double)steps ? (long)first : steps;
        }
        if (i == n - 1) end = end + 20 < steps ? end + 20 : steps;
        if (!word || an_sound_features(sound + a, b > a ? b - a : 0, rate, &e, &c, &p) != 0) snprintf(why, sizeof(why), "out of memory");
        else if (end <= start)
            snprintf(why, sizeof(why), "its word %d, \"%.*s\", is left with no sound: it ends at %.2f s, where the word before it does or the recording ends", i + 1,
                     (int)(w->len < 60 ? w->len : 60), text + w->at, w->end);
        else {
            memcpy(word, text + w->at, w->len);
            word[w->len] = '\0';
            an_sb_printf(&s, "%s{\"word\": ", i ? ", " : "");
            an_sb_json_str(&s, word);
            an_sb_printf(&s, ", \"duration\": %.2f, \"c1\": [", (double)(end - start) / per_second);
            for (long k = start; k < end; k++) an_sb_printf(&s, "%s%d", k > start ? ", " : "", codes[k]);
            an_sb_printf(&s, "], \"c2\": [");
            for (long k = start; k < end; k++) an_sb_printf(&s, "%s%d", k > start ? ", " : "", codes[steps + k]);
            an_sb_printf(&s, "], \"features\": {\"energy\": %d, \"spectral_centroid\": %d, \"pitch\": %d}}", e, c, p);
            start = end;
        }
        free(word);
    }
    if (!why[0] && an_sound_features(sound, samples, rate, &e, &c, &p) != 0) snprintf(why, sizeof(why), "out of memory");
    an_sb_printf(&s, "], \"global_features\": {\"energy\": %d, \"spectral_centroid\": %d, \"pitch\": %d}, \"interface_version\": %d}", e, c, p, AN_VOICE_VERSION);
    if (!why[0] && (s.oom || !s.buf)) snprintf(why, sizeof(why), "out of memory");
    if (!why[0]) {
        size_t before = out->len;
        an_sb_putn(out, s.buf, s.len);
        if (out->oom) {
            out->len = before;
            snprintf(why, sizeof(why), "out of memory");
        }
    }
    an_sb_free(&s);
    return why[0] ? vfail(err, errlen, "%s", why) : 0;
}

/* ---------- speaking ------------------------------------------------------ */

void an_voice_choice(an_pick_opts *p, uint64_t seed)
{
    memset(p, 0, sizeof(*p));
    p->temp = 0.4, p->top_k = 40, p->top_p = 0.9, p->min_p = 0.05;
    p->repeat = 1.1, p->last = 64; /* a token of the last 64 is that much less likely */
    p->seed = seed;
}

static int words_in(const char *text, size_t len)
{
    int n = 0;
    for (size_t i = 0; i < len; i++) n += text[i] != ' ' && (i == 0 || text[i - 1] == ' ');
    return n;
}

size_t an_voice_piece(const char *text, size_t from, size_t *len)
{
    enum { LEAST = 4, MOST = 40 };
    size_t n = strlen(text), end, comma = 0;
    int words = 0;
    while (from < n && text[from] == ' ') from++;
    for (end = from; end < n; end++) {
        char c = text[end];
        if (c != ' ' && (end == from || text[end - 1] == ' ') && ++words > MOST) { /* no end in sight: at the last comma, or here */
            end = comma ? comma : end;
            break;
        }
        if (c == ',' && words >= LEAST && end + 1 < n && text[end + 1] == ' ') comma = end + 1;
        if ((c == '.' || c == '?' || c == '!') && (end + 1 == n || text[end + 1] == ' ') && words >= LEAST) {
            end++;
            break;
        }
    }
    /* a few words left over are not a piece of their own */
    if (end < n && words <= MOST && words_in(text + end, n - end) < LEAST) end = n;
    while (end > from && text[end - 1] == ' ') end--;
    *len = end - from;
    return from;
}

int an_voice_prompt(const char *text, const char *profile, size_t profile_len, an_sb *out, char *err, size_t errlen)
{
    an_sb say, said, lines;
    an_jdoc *doc = NULL;
    const char *bad = NULL;
    char why[200] = "";
    static an_voice_stats unused;
    size_t frames = 0, before = out->len;
    an_sb_init(&say), an_sb_init(&said), an_sb_init(&lines);
    an_voice_text(text, &say);
    if (say.oom) bad = "out of memory";
    else if (!say.len) bad = "there is nothing to say: the text is empty";
    if (!bad && profile) {
        const an_json *root, *t, *words, *version;
        doc = an_json_parse(profile, profile_len, why, sizeof(why));
        root = doc ? an_jdoc_root(doc) : NULL;
        t = root && root->type == AN_J_OBJ ? an_json_get(root, "text") : NULL, words = t ? an_json_get(root, "words") : NULL;
        version = words ? an_json_get(root, "interface_version") : NULL;
        if (!doc) bad = why;
        else if (!t || t->type != AN_J_STR || !words || words->type != AN_J_ARR || words->u.arr.n < 1)
            bad = "it is not a speaker profile: \"text\" and \"words\" are what one has";
        else if (!version || whole(version, 1000) != AN_VOICE_VERSION) bad = "it is not a speaker profile of the kind OuteTTS 1.0 has: \"interface_version\" is not 3";
        else {
            an_voice_text(t->u.str.s, &said);
            if (!said.len) bad = said.oom ? "out of memory" : "its \"text\" is empty";
        }
        if (!bad) {
            /* what the voice said has to end as a sentence does, in the text and in its last word */
            char last = said.buf[said.len - 1];
            int stop = !(last == '.' || last == '?' || last == '!');
            memset(&unused, 0, sizeof(unused));
            bad = word_lines(words, &lines, &unused, &frames, stop);
            if (!bad) an_sb_printf(out, "<|im_start|>\n<|text_start|>%s%s %s<|text_end|>\n<|audio_start|>\n%s\n<|word_start|>", said.buf, stop ? "." : "", say.buf, lines.buf);
        }
    } else if (!bad) an_sb_printf(out, "<|im_start|>\n<|text_start|>%s<|text_end|>\n<|audio_start|>\n", say.buf);
    if (!bad && (out->oom || lines.oom)) bad = "out of memory";
    if (bad) out->len = before;
    if (bad && err && errlen) snprintf(err, errlen, "%s", bad);
    an_sb_free(&say), an_sb_free(&said), an_sb_free(&lines);
    an_jdoc_free(doc);
    return bad ? -1 : 0;
}

/* A whole number of up to four digits at p: where it ends, or NULL. */
static const char *code_at(const char *p, int *v)
{
    int n = 0;
    *v = 0;
    while (n < 4 && p[n] >= '0' && p[n] <= '9') *v = *v * 10 + (p[n] - '0'), n++;
    return n ? p + n : NULL;
}

int *an_voice_codes(const char *written, int most, int *steps, int *left_out)
{
    size_t room = strlen(written) / 16 + 1; /* the shortest pair is <|c1_0|><|c2_0|> */
    int *pairs = (int *)malloc(room * 2 * sizeof(int)), *codes, n = 0;
    *steps = 0, *left_out = 0;
    if (!pairs) return NULL;
    for (const char *p = written; (p = strstr(p, "<|c1_")) != NULL;) {
        int a, b;
        const char *q = code_at(p + 5, &a);
        if (q && strncmp(q, "|><|c2_", 7) == 0 && (q = code_at(q + 7, &b)) != NULL && strncmp(q, "|>", 2) == 0) {
            if (a < most && b < most) pairs[2 * n] = a, pairs[2 * n + 1] = b, n++;
            else ++*left_out;
            p = q + 2;
        } else p += 5;
    }
    codes = (int *)malloc(((size_t)n * 2 + 1) * sizeof(int));
    for (int t = 0; codes && t < n; t++) codes[t] = pairs[2 * t], codes[n + t] = pairs[2 * t + 1];
    free(pairs);
    if (codes) *steps = n;
    return codes;
}
