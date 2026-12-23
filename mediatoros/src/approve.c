#if defined(_WIN32)
#define _CRT_RAND_S
#else
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#endif

#include "mediatoros/approve.h"

#include "files.h"
#include "threads.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#if !defined(_WIN32)
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <sys/random.h>
#endif
#endif

#define ID_LEN 16 /* 64 random bits in hexadecimal */

struct an_approvals {
    FILE *requests, *answers;
    double timeout_s;
};

static int afail(char *err, size_t errlen, const char *fmt, const char *a)
{
    if (err && errlen) snprintf(err, errlen, fmt, a ? a : "");
    return -1;
}

/* ---------- files ------------------------------------------------------- */

static int random_id(char out[ID_LEN + 1])
{
    unsigned v[2];
#if defined(_WIN32)
    if (rand_s(&v[0]) != 0 || rand_s(&v[1]) != 0) return -1;
#else
    if (getentropy(v, sizeof(v)) != 0) return -1;
#endif
    snprintf(out, ID_LEN + 1, "%08x%08x", v[0], v[1]);
    return 0;
}

/* The folder has to be there, or be created, and be nobody else's. */
static int check_dir(const char *dir, int create, char *err, size_t errlen)
{
#if defined(_WIN32)
    WCHAR w[1024];
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, dir, -1, w, 1024) <= 0)
        return afail(err, errlen, "bad folder name: %s", dir);
    if (create) CreateDirectoryW(w, NULL);
    DWORD at = GetFileAttributesW(w);
    if (at == INVALID_FILE_ATTRIBUTES || !(at & FILE_ATTRIBUTE_DIRECTORY)) return afail(err, errlen, "no such folder: %s", dir);
#else
    struct stat st;
    if (create) mkdir(dir, 0700);
    if (stat(dir, &st) != 0 || !S_ISDIR(st.st_mode)) return afail(err, errlen, "no such folder: %s", dir);
    if (st.st_uid != geteuid() || (st.st_mode & (S_IWGRP | S_IWOTH)))
        return afail(err, errlen, "%s belongs to or can be changed by other users, who could then approve calls", dir);
#endif
    return 0;
}

/* mode is "rb", or "ab", which creates the file. Only a file that nobody else
 * can write to is opened: an answer in it has to come from this user. */
static FILE *open_in(const char *dir, const char *name, const char *mode, char *err, size_t errlen)
{
    char path[1100];
    FILE *f = NULL;
    if (snprintf(path, sizeof(path), "%s/%s", dir, name) < (int)sizeof(path)) {
#if defined(_WIN32)
        f = an_fopen(path, mode);
#else
        struct stat st;
        int fd = open(path, (mode[0] == 'a' ? O_WRONLY | O_APPEND | O_CREAT : O_RDONLY) | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0600);
        if (fd >= 0 && (fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_uid != geteuid() || (st.st_mode & (S_IWGRP | S_IWOTH)))) {
            close(fd);
            afail(err, errlen, "%s belongs to or can be changed by other users, who could then approve calls", path);
            return NULL;
        }
        f = fd >= 0 ? fdopen(fd, mode) : NULL;
        if (fd >= 0 && !f) close(fd);
#endif
    }
    if (!f) afail(err, errlen, mode[0] == 'a' ? "cannot write to the approvals folder %s" : "%s is not an approvals folder: its files are missing", dir);
    return f;
}

/* Adds sb as one line, in one write as far as the C library allows. */
static int add_line(FILE *f, an_sb *sb)
{
    an_sb_puts(sb, "\n");
    if (sb->oom || !sb->buf) return -1;
    return fwrite(sb->buf, 1, sb->len, f) == sb->len && fflush(f) == 0 ? 0 : -1;
}

/* Calls fn with each whole line of f that is a JSON object, from *pos on, and
 * moves *pos behind the last whole line. Lines that make no sense are passed
 * over. fn returns nonzero to stop. */
static int each_line(FILE *f, long *pos, int (*fn)(void *user, const an_json *line), void *user)
{
    an_sb line;
    int c, stop = 0;
    if (fseek(f, *pos, SEEK_SET) != 0) return 0;
    clearerr(f);
    an_sb_init(&line);
    while (!stop && (c = getc(f)) != EOF) {
        char ch = (char)c;
        if (c != '\n') {
            an_sb_putn(&line, &ch, 1);
            continue;
        }
        *pos = ftell(f);
        char perr[96];
        an_jdoc *d = line.buf && !line.oom ? an_json_parse(line.buf, line.len, perr, sizeof(perr)) : NULL;
        if (d && an_jdoc_root(d)->type == AN_J_OBJ) stop = fn(user, an_jdoc_root(d));
        an_jdoc_free(d);
        an_sb_free(&line);
        an_sb_init(&line);
    }
    an_sb_free(&line);
    return stop;
}

/* ---------- the daemon's side -------------------------------------------- */

an_approvals *an_approvals_open(const char *dir, double timeout_s, char *err, size_t errlen)
{
    if (check_dir(dir, 1, err, errlen) != 0) return NULL;
    an_approvals *a = (an_approvals *)calloc(1, sizeof(*a));
    if (!a) {
        afail(err, errlen, "out of memory%s", NULL);
        return NULL;
    }
    a->timeout_s = timeout_s;
    a->requests = open_in(dir, "requests.jsonl", "ab", err, errlen);
    FILE *make = a->requests ? open_in(dir, "answers.jsonl", "ab", err, errlen) : NULL; /* it has to exist to be read */
    if (make) {
        fclose(make);
        a->answers = open_in(dir, "answers.jsonl", "rb", err, errlen);
    }
    if (!a->answers) {
        an_approvals_close(a);
        return NULL;
    }
    return a;
}

void an_approvals_close(an_approvals *a)
{
    if (!a) return;
    if (a->requests) fclose(a->requests);
    if (a->answers) fclose(a->answers);
    free(a);
}

typedef struct {
    const char *id;
    an_answer answer;
} waiting;

static int match_answer(void *user, const an_json *line)
{
    waiting *w = (waiting *)user;
    const char *id = an_json_str(an_json_get(line, "id"), ""), *a = an_json_str(an_json_get(line, "answer"), "");
    if (strcmp(id, w->id) != 0) return 0;
    if (strcmp(a, "approve") == 0) w->answer = AN_ANSWER_YES;
    else if (strcmp(a, "deny") == 0) w->answer = AN_ANSWER_NO;
    return w->answer != AN_ANSWER_NONE;
}

static void put_field(an_sb *sb, const char *key, const char *value)
{
    if (!value || !value[0]) return;
    an_sb_printf(sb, ",\"%s\":", key);
    an_sb_json_str(sb, value);
}

an_answer an_approvals_ask(void *user, const an_approval *q)
{
    an_approvals *a = (an_approvals *)user;
    char id[ID_LEN + 1];
    waiting w = {id, AN_ANSWER_NONE};
    an_sb sb;
    if (random_id(id) != 0 || fseek(a->answers, 0, SEEK_END) != 0) return AN_ANSWER_NONE;
    long pos = ftell(a->answers); /* an answer cannot be older than its question */
    long long now = (long long)time(NULL);
    an_sb_init(&sb);
    an_sb_printf(&sb, "{\"id\":\"%s\",\"asked\":%lld,\"expires\":%lld", id, now,
                 now + (long long)(a->timeout_s + 0.999) + 1); /* now is up to a second ago already */
    put_field(&sb, "agent", q->agent);
    put_field(&sb, "tool", q->tool);
    put_field(&sb, "does", q->does);
    put_field(&sb, "capability", q->capability);
    put_field(&sb, "scope", q->scope);
    if (q->path && q->scope && strcmp(q->path, q->scope) != 0) put_field(&sb, "path", q->path);
    an_sb_puts(&sb, ",\"arguments\":");
    if (q->args) an_sb_json_value(&sb, q->args);
    else an_sb_puts(&sb, "{}");
    an_sb_puts(&sb, "}");
    int rc = add_line(a->requests, &sb);
    an_sb_free(&sb);
    if (rc != 0) return AN_ANSWER_NONE;

    double end = an_now_s() + a->timeout_s;
    while (!each_line(a->answers, &pos, match_answer, &w)) {
        double left = end - an_now_s();
        if (left <= 0) break;
        an_sleep_s(left < 0.1 ? left : 0.1);
    }
    an_sb_init(&sb);
    an_sb_printf(&sb, "{\"id\":\"%s\",\"closed\":\"%s\"}", id,
                 w.answer == AN_ANSWER_YES ? "approved" : w.answer == AN_ANSWER_NO ? "denied" : "no answer");
    add_line(a->requests, &sb);
    an_sb_free(&sb);
    return w.answer;
}

/* ---------- the person's side -------------------------------------------- */

typedef struct {
    char id[ID_LEN + 1];
    char closed[16]; /* "" while it waits */
    int answered;
    long long expires;
} question;

typedef struct {
    const char *only; /* look at this one, or NULL for all */
    question *q;
    int n, cap, oom;
    void (*fn)(void *user, const an_json *q);
    void *user;
} questions;

static question *find_q(questions *qs, const char *id)
{
    for (int i = qs->n - 1; i >= 0; i--) /* from the end: that is where the questions still open are */
        if (strcmp(qs->q[i].id, id) == 0) return &qs->q[i];
    return NULL;
}

static int note_request(void *user, const an_json *line)
{
    questions *qs = (questions *)user;
    const char *id = an_json_str(an_json_get(line, "id"), ""), *closed = an_json_str(an_json_get(line, "closed"), NULL);
    if (strlen(id) != ID_LEN || (qs->only && strcmp(id, qs->only) != 0)) return 0;
    if (closed) {
        question *q = find_q(qs, id);
        if (q) an_strlcpy(q->closed, closed, sizeof(q->closed));
        return 0;
    }
    if (qs->n == qs->cap) {
        int cap = qs->cap ? qs->cap * 2 : 64;
        question *more = (question *)realloc(qs->q, (size_t)cap * sizeof(*more));
        if (!more) {
            qs->oom = 1;
            return 1;
        }
        qs->q = more;
        qs->cap = cap;
    }
    question *q = &qs->q[qs->n++];
    memset(q, 0, sizeof(*q));
    an_strlcpy(q->id, id, sizeof(q->id));
    q->expires = (long long)an_json_num(an_json_get(line, "expires"), 0);
    return 0;
}

static int note_answer(void *user, const an_json *line)
{
    question *q = find_q((questions *)user, an_json_str(an_json_get(line, "id"), ""));
    if (q) q->answered = 1;
    return 0;
}

static int show(void *user, const an_json *line)
{
    questions *qs = (questions *)user;
    if (!an_json_get(line, "closed") && find_q(qs, an_json_str(an_json_get(line, "id"), ""))) qs->fn(qs->user, line);
    return 0;
}

static FILE *read_questions(const char *dir, questions *qs, char *err, size_t errlen)
{
    long pos = 0;
    if (check_dir(dir, 0, err, errlen) != 0) return NULL;
    FILE *r = open_in(dir, "requests.jsonl", "rb", err, errlen);
    if (!r) return NULL;
    each_line(r, &pos, note_request, qs);
    if (!qs->only) { /* the open ones are few, however many there have been */
        int kept = 0;
        long long now = (long long)time(NULL);
        for (int i = 0; i < qs->n; i++)
            if (!qs->q[i].closed[0] && qs->q[i].expires > now) qs->q[kept++] = qs->q[i];
        qs->n = kept;
    }
    FILE *a = open_in(dir, "answers.jsonl", "rb", err, errlen);
    if (!a) {
        fclose(r);
        return NULL;
    }
    pos = 0;
    each_line(a, &pos, note_answer, qs);
    fclose(a);
    if (!qs->oom) return r;
    afail(err, errlen, "out of memory%s", NULL);
    fclose(r);
    return NULL;
}

int an_approvals_pending(const char *dir, void (*fn)(void *user, const an_json *q), void *user, char *err, size_t errlen)
{
    questions qs;
    long pos = 0;
    int kept = 0;
    memset(&qs, 0, sizeof(qs));
    qs.fn = fn;
    qs.user = user;
    FILE *r = read_questions(dir, &qs, err, errlen);
    for (int i = 0; i < qs.n; i++)
        if (!qs.q[i].answered) qs.q[kept++] = qs.q[i];
    qs.n = kept;
    if (r && fn && kept > 0) each_line(r, &pos, show, &qs);
    free(qs.q);
    if (!r) return -1;
    fclose(r);
    return kept;
}

/* Fills out with the state of question id. Returns -1 if there is none. */
static int state_of(const char *dir, const char *id, question *out, char *err, size_t errlen)
{
    questions qs;
    memset(&qs, 0, sizeof(qs));
    qs.only = id;
    FILE *r = read_questions(dir, &qs, err, errlen);
    int rc = !r ? -1 : qs.n == 0 ? afail(err, errlen, "no request has the number %s", id) : 0;
    if (rc == 0) *out = qs.q[0];
    if (r) fclose(r);
    free(qs.q);
    return rc;
}

int an_approvals_answer(const char *dir, const char *id, int yes, char *err, size_t errlen)
{
    question q;
    if (strlen(id) != ID_LEN || strspn(id, "0123456789abcdef") != ID_LEN)
        return afail(err, errlen, "\"%s\" is not the number of a request", id);
    if (state_of(dir, id, &q, err, errlen) != 0) return -1;
    if (q.closed[0]) return afail(err, errlen, "too late, this request was closed: %s", q.closed);
    if (q.answered) return afail(err, errlen, "this request has its answer already%s", NULL);
    if (q.expires <= (long long)time(NULL)) return afail(err, errlen, "too late, nobody waits for this answer any more%s", NULL);

    an_sb sb;
    FILE *f = open_in(dir, "answers.jsonl", "ab", err, errlen);
    if (!f) return -1;
    an_sb_init(&sb);
    an_sb_printf(&sb, "{\"id\":\"%s\",\"answer\":\"%s\"}", id, yes ? "approve" : "deny");
    int rc = add_line(f, &sb);
    if (fclose(f) != 0) rc = -1;
    an_sb_free(&sb);
    if (rc != 0) return afail(err, errlen, "cannot write to the approvals folder %s", dir);

    for (int i = 0; i < 30; i++) { /* the daemon looks ten times a second */
        an_sleep_s(0.1);
        if (state_of(dir, id, &q, err, errlen) != 0) return -1;
        if (!q.closed[0]) continue;
        if (strcmp(q.closed, yes ? "approved" : "denied") == 0) return 0;
        return afail(err, errlen, "the answer was not taken, the request was closed: %s", q.closed);
    }
    return afail(err, errlen, "the answer is written, but the daemon that asked did not take it; is it still running?%s", NULL);
}

void an_sb_plain(an_sb *sb, const char *s, size_t len)
{
    for (size_t i = 0; i < len;) {
        unsigned char c = (unsigned char)s[i];
        unsigned cp = c;
        int more = c < 0x80 ? 0 : (c & 0xE0) == 0xC0 ? 1 : (c & 0xF0) == 0xE0 ? 2 : (c & 0xF8) == 0xF0 ? 3 : -1;
        if (c >= 0x20 && c < 0x7F) {
            an_sb_putn(sb, s + i++, 1);
            continue;
        }
        if (more > 0) cp = c & (0x3Fu >> more);
        for (int k = 1; k <= more; k++) {
            if (i + (size_t)k >= len || ((unsigned char)s[i + (size_t)k] & 0xC0) != 0x80) {
                more = -1;
                break;
            }
            cp = cp << 6 | ((unsigned char)s[i + (size_t)k] & 0x3F);
        }
        if (more < 0) an_sb_printf(sb, "\\x{%02X}", (unsigned)c);
        else an_sb_printf(sb, "\\u{%X}", cp);
        i += more < 0 ? 1 : (size_t)more + 1;
    }
}
