#if !defined(_WIN32)
#define _DEFAULT_SOURCE 1
#define _DARWIN_C_SOURCE 1
#endif
#include "../src/files.h"
#include "../src/threads.h"
#include "mediatoros/approve.h"
#include "t.h"

#include <stdlib.h>
#include <time.h>
#if defined(_WIN32)
#include <direct.h>
#else
#include <sys/stat.h>
#include <unistd.h>
#endif

static char g_dir[200], g_requests[240], g_answers[240];

static void setup(void)
{
#if defined(_WIN32)
    snprintf(g_dir, sizeof(g_dir), "test_approve_%lu", (unsigned long)GetCurrentProcessId());
#else
    char base[] = "/tmp/mediatoros-test-XXXXXX"; /* not the build folder, which may be on a drive without owners */
    CHECK(mkdtemp(base) != NULL);
    snprintf(g_dir, sizeof(g_dir), "%s", base);
#endif
    snprintf(g_requests, sizeof(g_requests), "%s/requests.jsonl", g_dir);
    snprintf(g_answers, sizeof(g_answers), "%s/answers.jsonl", g_dir);
}

static void cleanup(void)
{
    remove(g_requests);
    remove(g_answers);
#if defined(_WIN32)
    _rmdir(g_dir);
#else
    rmdir(g_dir);
#endif
}

static void append(const char *file, const char *text)
{
    FILE *f = an_fopen(file, "ab");
    CHECK(f && fputs(text, f) >= 0);
    if (f) fclose(f);
}

/* ---------- an agent's call, made on another thread ---------------------- */

typedef struct {
    an_toolbox tb;
    const char *tool, *args;
    an_call_status status;
    an_sb result;
    char err[300], audit[2000];
    int n_audit;
    an_mutex lock; /* for reading n_audit while the call is still going on */
    an_thread t;
} caller;

static int keep_audit(void *user, const char *line)
{
    caller *c = (caller *)user;
    an_mutex_lock(&c->lock);
    c->n_audit++;
    an_strlcpy(c->audit, line, sizeof(c->audit));
    an_mutex_unlock(&c->lock);
    return 0;
}

static void call_main(void *arg)
{
    caller *c = (caller *)arg;
    char err[100];
    an_jdoc *d = an_json_parse(c->args, strlen(c->args), err, sizeof(err));
    c->status = an_toolbox_call(&c->tb, c->tool, d ? an_jdoc_root(d) : NULL, &c->result, c->err, sizeof(c->err));
    an_jdoc_free(d);
}

static an_policy_set g_policy;
static an_system g_sys;

static void call(caller *c, an_approvals *a, const char *tool, const char *args)
{
    memset(c, 0, sizeof(*c));
    an_sb_init(&c->result);
    an_toolbox_init(&c->tb, &g_policy, "bot", &g_sys);
    an_mutex_init(&c->lock);
    c->tb.audit = keep_audit;
    c->tb.audit_user = c;
    c->tb.approve = a ? an_approvals_ask : NULL;
    c->tb.approve_user = a;
    c->tool = tool;
    c->args = args;
    CHECK(an_thread_start(&c->t, call_main, c) == 0);
}

typedef struct {
    int n;
    char id[4][32], json[4][1000];
} seen;

static void see(void *user, const an_json *q)
{
    seen *s = (seen *)user;
    an_sb sb;
    an_sb_init(&sb);
    an_sb_json_value(&sb, q);
    if (s->n < 4 && sb.buf) {
        an_strlcpy(s->id[s->n], an_json_str(an_json_get(q, "id"), ""), sizeof(s->id[0]));
        an_strlcpy(s->json[s->n], sb.buf, sizeof(s->json[0]));
    }
    s->n++;
    an_sb_free(&sb);
}

static int pending(seen *s)
{
    char err[300];
    memset(s, 0, sizeof(*s));
    int n = an_approvals_pending(g_dir, see, s, err, sizeof(err));
    CHECK(n == s->n);
    return n;
}

static void wait_pending(seen *s, int n)
{
    char err[300];
    for (int i = 0; i < 100 && pending(s) != n; i++) an_sleep_s(0.05);
    CHECK(s->n == n && an_approvals_pending(g_dir, NULL, NULL, err, sizeof(err)) == n);
}

static const char *PLAN = "{\"model\":\"small-3b-q4\",\"n_prompt\":100,\"n_out\":10}";

static void test_answers(void)
{
    char err[300];
    seen s;
    caller c, d;
    CHECK(an_approvals_pending(g_dir, see, &s, err, sizeof(err)) < 0); /* nothing there yet */
    an_approvals *a = an_approvals_open(g_dir, 30, err, sizeof(err)), *b = an_approvals_open(g_dir, 30, err, sizeof(err));
    CHECK(a && b && pending(&s) == 0);
    if (!a || !b) return;

    /* yes: the call runs, once, and the record says who let it */
    call(&c, a, "plan.place", PLAN);
    wait_pending(&s, 1);
    CHECK(strstr(s.json[0], "\"agent\":\"bot\"") && strstr(s.json[0], "\"tool\":\"plan.place\"") &&
          strstr(s.json[0], "\"arguments\":{\"model\":\"small-3b-q4\",\"n_prompt\":100,\"n_out\":10}") && !strstr(s.json[0], "\"scope\""));
    CHECK(an_approvals_answer(g_dir, s.id[0], 1, err, sizeof(err)) == 0);
    an_thread_join(&c.t);
    CHECK(c.status == AN_CALL_OK && c.result.len > 0 && c.n_audit == 1 && strstr(c.audit, "\"decision\":\"approved\""));
    CHECK(pending(&s) == 0);
    an_sb_free(&c.result);

    /* an answer for a number that never was */
    call(&c, a, "plan.place", PLAN);
    wait_pending(&s, 1);
    CHECK(an_approvals_answer(g_dir, "0123456789abcdef", 1, err, sizeof(err)) != 0 && strstr(err, "no request"));
    CHECK(an_approvals_answer(g_dir, "../x", 1, err, sizeof(err)) != 0 && strstr(err, "not the number"));
    /* no: it does not run */
    CHECK(an_approvals_answer(g_dir, s.id[0], 0, err, sizeof(err)) == 0);
    an_thread_join(&c.t);
    CHECK(c.status == AN_CALL_DENIED && c.result.len == 0 && c.n_audit == 1 && strstr(c.audit, "\"decision\":\"refused\"") && strstr(c.err, "said no"));
    CHECK(an_approvals_answer(g_dir, s.id[0], 1, err, sizeof(err)) != 0 && strstr(err, "too late") && strstr(err, "denied"));
    an_sb_free(&c.result);

    /* two daemons, one folder: each gets its own answer */
    call(&c, a, "plan.place", PLAN);
    wait_pending(&s, 1);
    char first[32];
    an_strlcpy(first, s.id[0], sizeof(first));
    call(&d, b, "plan.place", PLAN);
    wait_pending(&s, 2);
    CHECK(strcmp(s.id[0], first) == 0 && strcmp(s.id[1], first) != 0);
    CHECK(an_approvals_answer(g_dir, s.id[1], 1, err, sizeof(err)) == 0);
    an_thread_join(&d.t);
    CHECK(d.status == AN_CALL_OK && pending(&s) == 1);
    CHECK(an_approvals_answer(g_dir, first, 0, err, sizeof(err)) == 0);
    an_thread_join(&c.t);
    CHECK(c.status == AN_CALL_DENIED);
    an_sb_free(&c.result);
    an_sb_free(&d.result);

    /* only a whole, exact line is an answer, and the first one counts */
    call(&c, a, "plan.place", PLAN);
    wait_pending(&s, 1);
    char line[200];
    append(g_answers, "junk\n\n[1]\n{\"id\":\"ffffffffffffffff\",\"answer\":\"approve\"}\n{\"answer\":\"approve\"}\n");
    snprintf(line, sizeof(line), "{\"id\":\"%s\",\"answer\":\"yes\"}\n{\"id\":\"%s\"}\n{\"id\":\"%s\",\"answer\":", s.id[0], s.id[0], s.id[0]);
    append(g_answers, line);
    an_sleep_s(0.35);
    an_mutex_lock(&c.lock);
    CHECK(c.n_audit == 0); /* still waiting */
    an_mutex_unlock(&c.lock);
    append(g_answers, "\"deny\"}\n");
    snprintf(line, sizeof(line), "{\"id\":\"%s\",\"answer\":\"approve\"}\n", s.id[0]);
    append(g_answers, line);
    an_thread_join(&c.t);
    CHECK(c.status == AN_CALL_DENIED);
    an_sb_free(&c.result);
    an_approvals_close(a);
    an_approvals_close(b);
}

static void test_no_answer(void)
{
    char err[300];
    seen s;
    caller c;
    an_approvals *a = an_approvals_open(g_dir, 1.5, err, sizeof(err));
    double t0 = an_now_s();
    call(&c, a, "plan.place", PLAN);
    wait_pending(&s, 1);
    char id[32];
    an_strlcpy(id, s.id[0], sizeof(id));
    an_thread_join(&c.t);
    CHECK(c.status == AN_CALL_NEEDS_APPROVAL && c.result.len == 0 && c.n_audit == 1 && strstr(c.audit, "\"decision\":\"ask\"") && strstr(c.audit, "no answer"));
    CHECK(an_now_s() - t0 >= 1.49);
    CHECK(pending(&s) == 0 && an_approvals_answer(g_dir, id, 1, err, sizeof(err)) != 0 && strstr(err, "too late"));
    an_sb_free(&c.result);
    an_approvals_close(a);

    /* a daemon that died with a question open: it is not offered for ever, and an answer to it helps nobody */
    char line[300];
    snprintf(line, sizeof(line), "{\"id\":\"00000000000000aa\",\"asked\":1,\"expires\":%lld,\"tool\":\"x\"}\n", (long long)time(NULL) - 1);
    append(g_requests, line);
    CHECK(pending(&s) == 0 && an_approvals_answer(g_dir, "00000000000000aa", 1, err, sizeof(err)) != 0 && strstr(err, "too late"));
    snprintf(line, sizeof(line), "{\"id\":\"00000000000000ab\",\"asked\":1,\"expires\":%lld,\"tool\":\"x\"}\n", (long long)time(NULL) + 60);
    append(g_requests, line);
    CHECK(pending(&s) == 1);
    CHECK(an_approvals_answer(g_dir, "00000000000000ab", 1, err, sizeof(err)) != 0 && strstr(err, "still running"));
    CHECK(pending(&s) == 0); /* answered is answered */

    /* nobody to ask */
    call(&c, NULL, "plan.place", PLAN);
    an_thread_join(&c.t);
    CHECK(c.status == AN_CALL_NEEDS_APPROVAL && c.n_audit == 1);
    an_sb_free(&c.result);
}

static void test_paths(void)
{
    char err[300], args[300], json[600];
    seen s;
    caller c;
    /* a file: the person sees where it is, a denied one is not even asked about */
    snprintf(json, sizeof(json), "{\"agents\":[{\"name\":\"bot\",\"grants\":[{\"capability\":\"fs.read\",\"scope\":\"" ROOT "/\",\"effect\":\"ask\"},"
             "{\"capability\":\"fs.read\",\"scope\":\"" ROOT "/mediatoros-none/private\",\"effect\":\"deny\"}]}]}");
    an_jdoc *d = an_json_parse(json, strlen(json), err, sizeof(err));
    CHECK(d && an_policy_from_json(an_jdoc_root(d), &g_policy, err, sizeof(err)) == 0 && an_policy_resolve(&g_policy, err, sizeof(err)) == 0);
    an_jdoc_free(d);
    an_approvals *a = an_approvals_open(g_dir, 30, err, sizeof(err));
    snprintf(args, sizeof(args), "{\"path\":\"" ROOT "/mediatoros-none/x/../file.txt\"}");
    call(&c, a, "fs.read_text", args);
    wait_pending(&s, 1);
    CHECK(strstr(s.json[0], "\"scope\":\"" ROOT "/mediatoros-none/file.txt\"") && strstr(s.json[0], "\"capability\":\"fs.read\""));
    CHECK(an_approvals_answer(g_dir, s.id[0], 1, err, sizeof(err)) == 0);
    an_thread_join(&c.t);
    CHECK(c.status == AN_CALL_FAILED && strstr(c.audit, "\"decision\":\"approved\"") && (strstr(c.err, "no such file") || strstr(c.err, "No such file")));
    an_sb_free(&c.result);
    call(&c, a, "fs.read_text", "{\"path\":\"" ROOT "/mediatoros-none/private/x\"}");
    an_thread_join(&c.t);
    CHECK(c.status == AN_CALL_DENIED && pending(&s) == 0 && strstr(c.audit, "\"decision\":\"deny\""));
    an_sb_free(&c.result);
#if !defined(_WIN32)
    /* through a link: both names are shown */
    char link[300], target[300];
    snprintf(link, sizeof(link), "%s/link", g_dir);
    snprintf(target, sizeof(target), "%s/requests.jsonl", g_dir);
    CHECK(symlink(target, link) == 0);
    snprintf(args, sizeof(args), "{\"path\":\"%s\"}", link);
    call(&c, a, "fs.read_text", args);
    wait_pending(&s, 1);
    CHECK(strstr(s.json[0], "/link\"") && strstr(s.json[0], "\"path\":\"/") && strstr(s.json[0], "/requests.jsonl\",\"arguments\""));
    /* the link moves after the question: what was approved is what is read */
    CHECK(remove(link) == 0 && symlink("/etc/hostname", link) == 0);
    CHECK(an_approvals_answer(g_dir, s.id[0], 1, err, sizeof(err)) == 0);
    an_thread_join(&c.t);
    CHECK(c.status == AN_CALL_OK && strstr(c.result.buf, "asked"));
    an_sb_free(&c.result);
    remove(link);
    /* another file in its place: not that one either */
    snprintf(target, sizeof(target), "%s/other", g_dir);
    append(link, "first");
    append(target, "second");
    call(&c, a, "fs.read_text", args);
    wait_pending(&s, 1);
    CHECK(rename(target, link) == 0 && an_approvals_answer(g_dir, s.id[0], 1, err, sizeof(err)) == 0);
    an_thread_join(&c.t);
    CHECK(c.status == AN_CALL_FAILED && strstr(c.err, "replaced") && c.result.len == 0);
    an_sb_free(&c.result);
    remove(link);
#endif
    an_approvals_close(a);

    const char *paths[AN_MAX_GRANTS];
    an_toolbox tb;
    an_toolbox_init(&tb, &g_policy, "bot", &g_sys);
    CHECK(an_toolbox_read_paths(&tb, paths) == 1 && strcmp(paths[0], ROOT "/") == 0);
    an_toolbox_init(&tb, &g_policy, "nobody", &g_sys);
    CHECK(an_toolbox_read_paths(&tb, paths) == 0);
}

static void test_folder(void)
{
    char err[300];
    CHECK(an_approvals_open("no/such/place", 1, err, sizeof(err)) == NULL && strstr(err, "no such folder"));
#if !defined(_WIN32)
    CHECK(chmod(g_dir, 0777) == 0);
    CHECK(an_approvals_open(g_dir, 1, err, sizeof(err)) == NULL && strstr(err, "other users"));
    CHECK(an_approvals_pending(g_dir, NULL, NULL, err, sizeof(err)) < 0);
    CHECK(chmod(g_dir, 0700) == 0);
    /* the same for the files in it, whatever the umask was when they were made */
    remove(g_requests);
    remove(g_answers);
    mode_t was = umask(0);
    an_approvals *a = an_approvals_open(g_dir, 1, err, sizeof(err));
    umask(was);
    struct stat st;
    CHECK(a && stat(g_answers, &st) == 0 && (st.st_mode & 0777) == 0600 && stat(g_requests, &st) == 0 && (st.st_mode & 0777) == 0600);
    an_approvals_close(a);
    const char *files[2] = {g_requests, g_answers};
    for (int i = 0; i < 2; i++) {
        CHECK(chmod(files[i], 0620) == 0);
        CHECK(an_approvals_open(g_dir, 1, err, sizeof(err)) == NULL && strstr(err, "other users") && strstr(err, files[i]));
        CHECK(an_approvals_pending(g_dir, NULL, NULL, err, sizeof(err)) < 0 && strstr(err, "other users"));
        CHECK(chmod(files[i], 0600) == 0);
    }
    CHECK(an_approvals_pending(g_dir, NULL, NULL, err, sizeof(err)) == 0);
#endif
}

static int plain_is(const char *in, size_t len, const char *want)
{
    an_sb sb;
    an_sb_init(&sb);
    an_sb_plain(&sb, in, len);
    int same = sb.buf ? strcmp(sb.buf, want) == 0 : want[0] == 0;
    if (!same) fprintf(stderr, "got %s\n", sb.buf ? sb.buf : "(nothing)");
    an_sb_free(&sb);
    return same;
}

static void test_plain(void)
{
    CHECK(plain_is("a b~\\", 5, "a b~\\") && plain_is("", 0, ""));
    CHECK(plain_is("\x1b[2J\n\x7f", 6, "\\u{1B}[2J\\u{A}\\u{7F}") || plain_is("\x1b[2J\n\x7f", 6, "\\u{1B}[2J\\u{A}"));
    CHECK(plain_is("\xE2\x80\xAEx\xC3\xA9\xF0\x9F\x98\x80", 10, "\\u{202E}x\\u{E9}\\u{1F600}"));
    CHECK(plain_is("\xFF\x80\xE2\x80", 4, "\\x{FF}\\x{80}\\x{E2}\\x{80}") && plain_is("\xC3" "A", 2, "\\x{C3}A"));
}

int main(void)
{
    char err[200];
    const char *json = "{\"agents\":[{\"name\":\"bot\",\"grants\":[{\"capability\":\"infer.plan\",\"effect\":\"ask\"}]}]}";
    an_jdoc *d = an_json_parse(json, strlen(json), err, sizeof(err));
    CHECK(d && an_policy_from_json(an_jdoc_root(d), &g_policy, err, sizeof(err)) == 0);
    an_jdoc_free(d);
    CHECK(an_profile_get("laptop-unified", &g_sys, err, sizeof(err)) == 0);
    setup();
    test_answers();
    test_no_answer();
    test_paths();
    test_folder();
    test_plain();
    cleanup();
    return t_report("approve");
}
