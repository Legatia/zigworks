/* Pictures: from the files a person has to the rows a model takes. See pictures.h. */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#endif

#include "pictures.h"

#include "files.h"
#include "mediatoros/json.h"
#include "pairs.h"

#include <ctype.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <dirent.h>
#include <sys/stat.h>
#endif

static int pfail(char *err, size_t errlen, const char *fmt, const char *a, const char *b)
{
    if (err && errlen) snprintf(err, errlen, fmt, a, b);
    return -1;
}

/* ---------- files ------------------------------------------------------- */

unsigned char *an_read_whole(const char *path, size_t most, size_t *len, char *err, size_t errlen)
{
    FILE *f = path ? an_fopen(path, "rb") : NULL;
    unsigned char *buf = NULL;
    size_t n = 0, room = 0;
    if (len) *len = 0;
    if (!f || !len) {
        if (f) fclose(f);
        pfail(err, errlen, "cannot read %s", path ? path : "a file without a name", NULL);
        return NULL;
    }
    for (;;) {
        if (n == room) { /* one byte more than is taken, to see that there is more */
            size_t more = room ? room * 2 : 65536;
            if (more > most + 1) more = most + 1;
            unsigned char *b = more > room ? (unsigned char *)realloc(buf, more) : NULL;
            if (!b) {
                if (more > room) pfail(err, errlen, "out of memory for %s", path, NULL);
                else if (err && errlen) snprintf(err, errlen, "%s is larger than %zu MB", path, most >> 20);
                goto bad;
            }
            buf = b, room = more;
        }
        size_t k = fread(buf + n, 1, room - n, f);
        n += k;
        if (k == 0) break;
    }
    if (ferror(f) || n == 0) {
        pfail(err, errlen, ferror(f) ? "cannot read %s" : "%s is empty", path, NULL);
        goto bad;
    }
    if (n > most) {
        if (err && errlen) snprintf(err, errlen, "%s is larger than %zu MB", path, most >> 20);
        goto bad;
    }
    fclose(f);
    *len = n;
    return buf;
bad:
    fclose(f);
    free(buf);
    return NULL;
}

static int is_slash(char c)
{
#if defined(_WIN32)
    return c == '/' || c == '\\';
#else
    return c == '/';
#endif
}

static int from_the_root(const char *name)
{
#if defined(_WIN32)
    if (isalpha((unsigned char)name[0]) && name[1] == ':') return 1;
#endif
    return is_slash(name[0]);
}

int an_path_beside(const char *namer, const char *name, char *out, size_t outlen)
{
    size_t folder = 0;
    if (!namer || !name || !name[0] || !out) return -1;
    if (!from_the_root(name))
        for (size_t i = 0; namer[i]; i++)
            if (is_slash(namer[i])) folder = i + 1;
    return snprintf(out, outlen, "%.*s%s", (int)folder, namer, name) < (int)outlen ? 0 : -1;
}

int an_file_mark(const char *path, char *out, size_t outlen, char *err, size_t errlen)
{
    static unsigned char buf[1 << 16];
    FILE *f = path ? an_fopen(path, "rb") : NULL;
    unsigned long long h = 14695981039346656037ull, bytes = 0; /* FNV-1a: not against someone who means harm, but against a mix-up */
    size_t k;
    if (!f) return pfail(err, errlen, "cannot read %s", path ? path : "a file without a name", NULL);
    while ((k = fread(buf, 1, sizeof(buf), f)) > 0) {
        for (size_t i = 0; i < k; i++) h = (h ^ buf[i]) * 1099511628211ull;
        bytes += k;
    }
    int bad = ferror(f);
    fclose(f);
    if (bad || bytes == 0) return pfail(err, errlen, bad ? "cannot read %s" : "%s is empty", path, NULL);
    return snprintf(out, outlen, "%016llx-%llu", h, bytes) < (int)outlen ? 0 : pfail(err, errlen, "no room for the mark of %s", path, NULL);
}

/* ---------- folders ----------------------------------------------------- */

static int by_name(const void *a, const void *b) { return strcmp(*(const char *const *)a, *(const char *const *)b); }

void an_names_free(char **names, int n)
{
    for (int i = 0; names && i < n; i++) free(names[i]);
    free(names);
}

static int add_name(char ***names, int *n, int *room, const char *name)
{
    if (*n == *room) {
        int more = *room ? *room * 2 : 64;
        char **p = (char **)realloc(*names, (size_t)more * sizeof(char *));
        if (!p) return -1;
        *names = p, *room = more;
    }
    size_t len = strlen(name) + 1;
    char *copy = (char *)malloc(len);
    if (!copy) return -1;
    memcpy(copy, name, len);
    (*names)[(*n)++] = copy;
    return 0;
}

int an_folder_list(const char *dir, int folders, char ***names, char *err, size_t errlen)
{
    int n = 0, room = 0, bad = 0;
    if (!dir || !dir[0] || !names) return pfail(err, errlen, "a folder is needed", NULL, NULL);
    *names = NULL;
#if defined(_WIN32)
    WCHAR w[AN_FS_PATH_MAX + 4];
    WIN32_FIND_DATAW d;
    int len = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, dir, -1, w, AN_FS_PATH_MAX);
    if (len < 2) return pfail(err, errlen, "%s is no folder that can be opened", dir, NULL);
    wcscpy(w + len - 1, is_slash(dir[strlen(dir) - 1]) ? L"*" : L"\\*");
    HANDLE h = FindFirstFileW(w, &d);
    if (h == INVALID_HANDLE_VALUE) return pfail(err, errlen, "%s is no folder that can be opened", dir, NULL);
    do {
        char name[AN_FS_PATH_MAX];
        int is_folder = (d.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
        if (d.cFileName[0] == L'.' || is_folder != (folders != 0)) continue;
        if (!WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, d.cFileName, -1, name, sizeof(name), NULL, NULL)) continue;
        if (n == AN_PICTURES_MOST || add_name(names, &n, &room, name) != 0) bad = 1;
    } while (!bad && FindNextFileW(h, &d));
    if (!bad && GetLastError() != ERROR_NO_MORE_FILES) bad = 1;
    FindClose(h);
#else
    DIR *d = opendir(dir);
    struct dirent *e;
    if (!d) return pfail(err, errlen, "%s is no folder that can be opened", dir, NULL);
    while (!bad && (errno = 0, e = readdir(d)) != NULL) {
        char path[4200];
        struct stat st;
        if (e->d_name[0] == '.') continue;
        if (snprintf(path, sizeof(path), "%s/%s", dir, e->d_name) >= (int)sizeof(path) || stat(path, &st) != 0) continue;
        if ((S_ISDIR(st.st_mode) != 0) != (folders != 0) || (!folders && !S_ISREG(st.st_mode))) continue;
        if (n == AN_PICTURES_MOST || add_name(names, &n, &room, e->d_name) != 0) bad = 1;
    }
    if (errno) bad = 1;
    closedir(d);
#endif
    if (bad) {
        an_names_free(*names, n);
        *names = NULL;
        return pfail(err, errlen, "%s could not be read to its end, or holds more than 100000 of a kind", dir, NULL);
    }
    if (n) qsort(*names, (size_t)n, sizeof(char *), by_name);
    return n;
}

/* ---------- lists ------------------------------------------------------- */

void an_picture_list_free(an_picture_list *l)
{
    if (!l) return;
    for (int i = 0; l->file && i < l->n; i++) free(l->file[i]);
    free(l->file);
    free(l->kind);
    free(l->line);
    memset(l, 0, sizeof(*l));
}

/* A kind's name is what it is shown as and kept as: short, and nothing that is not to be printed. */
static int kind_of(an_picture_list *l, const char *name, char *err, size_t errlen)
{
    size_t len = strlen(name);
    if (len == 0 || len >= AN_SORT_NAME) return pfail(err, errlen, "the name of a kind has 1 to 99 bytes", NULL, NULL);
    for (size_t i = 0; i < len; i++)
        if ((unsigned char)name[i] < 32 || name[i] == 127) return pfail(err, errlen, "the name of a kind has something in it that is not a letter", NULL, NULL);
    for (int k = 0; k < l->kinds; k++)
        if (strcmp(l->names[k], name) == 0) return k;
    if (l->kinds == AN_SORT_MOST) return pfail(err, errlen, "there are more than 100 kinds", NULL, NULL);
    memcpy(l->names[l->kinds], name, len + 1);
    return l->kinds++;
}

static int add_picture(an_picture_list *l, int *room, const char *file, int kind, int line)
{
    if (l->n == AN_PICTURES_MOST) return -1;
    if (l->n == *room) {
        int more = *room ? *room * 2 : 64;
        char **f = (char **)realloc(l->file, (size_t)more * sizeof(char *));
        if (f) l->file = f;
        int *k = f ? (int *)realloc(l->kind, (size_t)more * sizeof(int)) : NULL;
        if (k) l->kind = k;
        int *n = k ? (int *)realloc(l->line, (size_t)more * sizeof(int)) : NULL;
        if (!n) return -1;
        l->line = n, *room = more;
    }
    size_t len = strlen(file) + 1;
    char *copy = (char *)malloc(len);
    if (!copy) return -1;
    memcpy(copy, file, len);
    l->file[l->n] = copy, l->kind[l->n] = kind, l->line[l->n] = line;
    l->n++;
    return 0;
}

int an_picture_list_read(const char *path, int kinds_needed, an_picture_list *out, char *err, size_t errlen)
{
    char why[300] = "", file[AN_FS_PATH_MAX];
    size_t len = 0, at = 0;
    int number = 0, room = 0;
    if (!out) return -1;
    memset(out, 0, sizeof(*out));
    char *text = (char *)an_read_whole(path, AN_JSON_MAX_BYTES, &len, err, errlen);
    if (!text) return -1;
    if (memchr(text, 0, len) || an_utf8_valid_len(text, len) != len) {
        free(text);
        return pfail(err, errlen, "%s is not a text in UTF-8", path, NULL);
    }
    if (len >= 3 && memcmp(text, "\xEF\xBB\xBF", 3) == 0) at = 3;
    while (at < len && !why[0]) {
        const char *line = text + at, *nl = (const char *)memchr(line, '\n', len - at);
        size_t n = nl ? (size_t)(nl - line) : len - at, i = 0;
        at += n + 1;
        number++;
        while (i < n && (line[i] == ' ' || line[i] == '\t' || line[i] == '\r')) i++;
        if (i == n) continue;
        an_jdoc *doc = an_json_parse(line, n, why, sizeof(why));
        const an_json *root = doc ? an_jdoc_root(doc) : NULL;
        const an_json *p = root && root->type == AN_J_OBJ ? an_json_get(root, "picture") : NULL, *k = p ? an_json_get(root, "kind") : NULL;
        int kind = -1;
        if (!doc) {
        } else if (root->type != AN_J_OBJ || !p || p->type != AN_J_STR || p->u.str.len == 0 || (k && k->type != AN_J_STR) || (!k && kinds_needed))
            snprintf(why, sizeof(why), "a line has to be {\"picture\": \"FILE\"%s", kinds_needed ? ", \"kind\": \"NAME\"}" : "}, and may say \"kind\": \"NAME\" too");
        else if (!an_json_keys_ok(root, " picture kind ", why, sizeof(why))) {
        } else if (k && (kind = kind_of(out, k->u.str.s, why, sizeof(why))) < 0) {
        } else if (an_path_beside(path, p->u.str.s, file, sizeof(file)) != 0) an_strlcpy(why, "the name of the picture is too long", sizeof(why));
        else if (add_picture(out, &room, file, kind, number) != 0) an_strlcpy(why, "out of memory, or more than 100000 pictures", sizeof(why));
        an_jdoc_free(doc);
    }
    free(text);
    if (!why[0] && out->n > 0) return 0;
    if (err && errlen) {
        if (why[0]) snprintf(err, errlen, "%s: line %d: %s", path, number, why);
        else snprintf(err, errlen, "%s names no pictures", path);
    }
    an_picture_list_free(out);
    return -1;
}

static int ends_as_a_picture(const char *name)
{
    static const char *const ENDS[] = {".jpg", ".jpeg", ".png", ".bmp", ".gif"};
    size_t len = strlen(name);
    for (size_t e = 0; e < sizeof(ENDS) / sizeof(ENDS[0]); e++) {
        size_t k = strlen(ENDS[e]), i = 0;
        if (len <= k) continue;
        while (i < k && tolower((unsigned char)name[len - k + i]) == ENDS[e][i]) i++;
        if (i == k) return 1;
    }
    return 0;
}

/* The pictures in one folder, as of that kind. */
static int add_folder(an_picture_list *l, int *room, const char *dir, int kind, char *err, size_t errlen)
{
    char **names = NULL, file[AN_FS_PATH_MAX];
    int n = an_folder_list(dir, 0, &names, err, errlen), rc = 0;
    if (n < 0) return -1;
    for (int i = 0; i < n && rc == 0; i++) {
        if (!ends_as_a_picture(names[i])) l->left_out++;
        else if (snprintf(file, sizeof(file), "%s/%s", dir, names[i]) >= (int)sizeof(file) || add_picture(l, room, file, kind, 0) != 0)
            rc = pfail(err, errlen, "%s: out of memory, a name that is too long, or more than 100000 pictures", dir, NULL);
    }
    an_names_free(names, n);
    return rc;
}

int an_picture_list_folder(const char *dir, int kinds_needed, an_picture_list *out, char *err, size_t errlen)
{
    char **kinds = NULL, sub[AN_FS_PATH_MAX], why[200] = "";
    int room = 0, rc = 0;
    if (!out) return -1;
    memset(out, 0, sizeof(*out));
    int n = an_folder_list(dir, 1, &kinds, err, errlen);
    if (n < 0) return -1;
    for (int i = 0; i < n && rc == 0; i++) {
        int kind = kind_of(out, kinds[i], why, sizeof(why)), before = out->n;
        if (kind < 0) rc = pfail(err, errlen, "%s: %s", dir, why);
        else if (snprintf(sub, sizeof(sub), "%s/%s", dir, kinds[i]) >= (int)sizeof(sub)) rc = pfail(err, errlen, "%s: a name that is too long", dir, NULL);
        else rc = add_folder(out, &room, sub, kind, err, errlen);
        if (rc == 0 && out->n == before) rc = pfail(err, errlen, "the folder %s holds no pictures (files that end in " AN_PICTURE_ENDINGS ")", sub, NULL);
    }
    an_names_free(kinds, n);
    if (rc == 0 && !kinds_needed) rc = add_folder(out, &room, dir, -1, err, errlen);
    if (rc == 0 && out->n == 0)
        rc = pfail(err, errlen, kinds_needed ? "%s has no folders: it takes one for each kind, named as the kind, with the pictures in it"
                                             : "%s holds no pictures (files that end in " AN_PICTURE_ENDINGS ")", dir, NULL);
    if (rc != 0) an_picture_list_free(out);
    return rc;
}

/* ---------- rows -------------------------------------------------------- */

/* Looks at the picture in a file. */
static int see_file(an_llama_eyes *e, const char *path, an_seen *seen, char *err, size_t errlen)
{
    char why[400] = "";
    size_t len = 0;
    memset(seen, 0, sizeof(*seen));
    if (!e || !path) return pfail(err, errlen, "a picture and what looks at it are needed", NULL, NULL);
    unsigned char *file = an_read_whole(path, AN_PICTURE_BYTES, &len, err, errlen);
    if (!file) return -1;
    int rc = an_llama_see(e, file, len, seen, why, sizeof(why));
    free(file);
    return rc == 0 ? 0 : pfail(err, errlen, "%s: %s", path, why);
}

int an_picture_row(an_llama_eyes *e, const char *path, float *row, char *err, size_t errlen)
{
    an_seen seen;
    if (!row || see_file(e, path, &seen, err, errlen) != 0) return -1;
    int width = an_llama_eyes_width(e);
    for (int c = 0; c < width; c++) {
        double sum = 0;
        for (int r = 0; r < seen.n_rows; r++) sum += seen.rows[(size_t)r * (size_t)width + (size_t)c];
        row[c] = (float)(sum / seen.n_rows);
    }
    an_seen_free(&seen);
    return 0;
}

int an_eyes_fit(const char *made, const char *from, int layer_width, int width)
{
    if (!made || !from) return 0;
    size_t mark = strcspn(from, " ");
    return mark > 0 && strncmp(made, from, mark) == 0 && (made[mark] == ' ' || made[mark] == '\0') && layer_width == width && width > 0;
}

/* ---------- the pictures of a training ---------------------------------- */

typedef struct {
    char *path;
    int32_t *tokens; /* as an_seen has them */
    int n, first_row, n_rows;
} album_picture;

struct an_album {
    an_llama_model *words;
    an_llama_eyes *eyes;
    char namer[AN_FS_PATH_MAX];
    album_picture *pic;
    int n, room;
    float *rows;
    int n_rows, rows_room, width;
    void (*looked)(void *user, int pictures);
    void *user;
};

an_album *an_album_new(an_llama_model *words, an_llama_eyes *eyes, const char *namer, void (*looked)(void *user, int pictures), void *user)
{
    an_album *a = words && namer && strlen(namer) < AN_FS_PATH_MAX ? (an_album *)calloc(1, sizeof(*a)) : NULL;
    if (!a) return NULL;
    a->words = words, a->eyes = eyes, a->looked = looked, a->user = user;
    a->width = eyes ? an_llama_eyes_width(eyes) : 0;
    an_strlcpy(a->namer, namer, sizeof(a->namer));
    return a;
}

void an_album_free(an_album *a)
{
    if (!a) return;
    for (int i = 0; i < a->n; i++) free(a->pic[i].path), free(a->pic[i].tokens);
    free(a->pic);
    free(a->rows);
    free(a);
}

const float *an_album_rows(const an_album *a, int *n_rows)
{
    if (n_rows) *n_rows = a ? a->n_rows : 0;
    return a ? a->rows : NULL;
}

int an_album_pictures(const an_album *a) { return a ? a->n : 0; }
int an_album_width(const an_album *a) { return a ? a->width : 0; }

void an_album_done_looking(an_album *a)
{
    if (a) a->eyes = NULL;
}

/* The picture at path: looked at now, if it was not before. */
static const album_picture *album_get(an_album *a, const char *path, char *err, size_t errlen)
{
    an_seen seen;
    for (int i = 0; i < a->n; i++)
        if (strcmp(a->pic[i].path, path) == 0) return &a->pic[i];
    if (!a->eyes) {
        pfail(err, errlen, a->width ? "%s was not looked at when there was something to look with"
                                    : "it names a picture, which takes the part of the model that looks at pictures: --eyes FILE", path, NULL);
        return NULL;
    }
    if (see_file(a->eyes, path, &seen, err, errlen) != 0) return NULL;
    size_t width = (size_t)a->width, len = strlen(path) + 1;
    char *copy = (char *)malloc(len);
    const char *why = NULL;
    if (!seen.piecewise)
        why = "%s: this model reads a picture all at once, or places it in two directions, which is not how this program trains or runs one";
    else if (!copy || seen.n_rows > INT32_MAX / 2 - a->n_rows) why = "%s: out of memory";
    if (!why && a->n == a->room) {
        int more = a->room ? a->room * 2 : 16;
        album_picture *p = (album_picture *)realloc(a->pic, (size_t)more * sizeof(*p));
        if (p) a->pic = p, a->room = more;
        else why = "%s: out of memory";
    }
    if (!why && a->n_rows + seen.n_rows > a->rows_room) {
        int more = a->rows_room > seen.n_rows ? a->rows_room * 2 : a->rows_room + seen.n_rows;
        float *r = (size_t)more <= SIZE_MAX / sizeof(float) / width ? (float *)realloc(a->rows, (size_t)more * width * sizeof(float)) : NULL;
        if (r) a->rows = r, a->rows_room = more;
        else why = "%s: out of memory for the rows of the pictures";
    }
    if (why) {
        pfail(err, errlen, why, path, NULL);
        free(copy);
        an_seen_free(&seen);
        return NULL;
    }
    memcpy(copy, path, len);
    memcpy(a->rows + (size_t)a->n_rows * width, seen.rows, (size_t)seen.n_rows * width * sizeof(float));
    album_picture *p = &a->pic[a->n++];
    p->path = copy, p->tokens = seen.tokens, p->n = seen.n, p->first_row = a->n_rows, p->n_rows = seen.n_rows;
    a->n_rows += seen.n_rows;
    seen.tokens = NULL; /* the album's now */
    an_seen_free(&seen);
    if (a->looked) a->looked(a->user, a->n);
    return p;
}

int an_album_tokens(an_album *a, void *m, const an_turn *turns, int n, const char *picture, int32_t *out, int8_t *learn, int max, char *err,
                    size_t errlen)
{
    char path[AN_FS_PATH_MAX];
    if (!a || !m) return pfail(err, errlen, "a model is needed", NULL, NULL);
    if (!picture) return an_llama_chat(m, turns, n, out, learn, max, err, errlen);
    if (an_path_beside(a->namer, picture, path, sizeof(path)) != 0) return pfail(err, errlen, "the name of the picture is too long", NULL, NULL);
    const album_picture *p = album_get(a, path, err, errlen);
    if (!p) return -1;
    an_seen seen = {p->tokens, p->n, NULL, p->n_rows, 1};
    return an_llama_chat_seen(m, turns, n, &seen, p->first_row, out, learn, max, err, errlen);
}

int an_album_chat(void *album, const an_turn *turns, int n, const char *picture, int32_t *out, int8_t *learn, int max, char *err, size_t errlen)
{
    an_album *a = (an_album *)album;
    return an_album_tokens(a, a ? a->words : NULL, turns, n, picture, out, learn, max, err, errlen);
}
