#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#if defined(__linux__)
#define _GNU_SOURCE 1
#endif
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#endif

#include "../src/files.h"
#include "mediatoros/backend.h"
#include "mediatoros/tools.h"
#include "t.h"

#include <stdlib.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#endif
#if defined(__linux__)
#include <sched.h>
#include <sys/mount.h>
#endif

static void on_use(void *user, int yes)
{
    int *use = (int *)user;
    if (yes ? use[0] != use[1] : use[0] != use[1] + 1) use[2]++;
    use[yes ? 0 : 1]++;
}

static an_policy_set g_policy; /* large; keep it off the stack */
static int g_audit_lines;
static char g_last_decision[32];

static int g_audit_full; /* the log takes nothing more, as on a full disk */

static int audit_sink(void *user, const char *line)
{
    (void)user;
    if (g_audit_full) return -1;
    an_jdoc *d = an_json_parse(line, strlen(line), NULL, 0);
    CHECK(d != NULL); /* every audit record is valid JSON */
    if (d) {
        const an_json *r = an_jdoc_root(d);
        an_strlcpy(g_last_decision, an_json_str(an_json_get(r, "decision"), ""), sizeof(g_last_decision));
        CHECK(an_json_get(r, "ts") && an_json_get(r, "agent") && an_json_get(r, "tool"));
        an_jdoc_free(d);
    }
    g_audit_lines++;
    return 0;
}

static int load_policy(const char *json, an_policy_set *out)
{
    char err[200];
    an_jdoc *d = an_json_parse(json, strlen(json), err, sizeof(err));
    if (!d) return -1;
    int rc = an_policy_from_json(an_jdoc_root(d), out, err, sizeof(err));
    an_jdoc_free(d);
    return rc;
}

/* Calls a tool with arguments given as JSON text; checks the audit trail. */
static an_call_status call(an_toolbox *tb, const char *tool, const char *args_json, an_sb *result, const char *want_decision)
{
    char err[256];
    an_jdoc *d = args_json ? an_json_parse(args_json, strlen(args_json), NULL, 0) : NULL;
    int before = g_audit_lines;
    CHECK(!args_json || d);
    an_sb_clear(result);
    an_call_status st = an_toolbox_call(tb, tool, d ? an_jdoc_root(d) : NULL, result, err, sizeof(err));
    CHECK(g_audit_lines == before + 1); /* exactly one record per call, whatever the outcome */
    CHECK(strcmp(g_last_decision, want_decision) == 0);
    if (st != AN_CALL_OK) CHECK(err[0] != '\0');
    an_jdoc_free(d);
    return st;
}

static an_jdoc *rpc(an_rpc *r, const char *line, an_sb *out)
{
    an_sb_clear(out);
    an_rpc_handle(r, line, strlen(line), out);
    if (out->len == 0) return NULL;
    an_jdoc *d = an_json_parse(out->buf, out->len, NULL, 0);
    CHECK(d != NULL);
    if (d) CHECK(strcmp(an_json_str(an_json_get(an_jdoc_root(d), "jsonrpc"), ""), "2.0") == 0);
    CHECK(strchr(out->buf, '\n') == NULL); /* one response, one line */
    return d;
}

static double rpc_error_code(an_rpc *r, const char *line, an_sb *out)
{
    an_jdoc *d = rpc(r, line, out);
    double code = d ? an_json_num(an_json_get(an_json_get(an_jdoc_root(d), "error"), "code"), 0) : 0;
    if (d) CHECK(an_json_get(an_jdoc_root(d), "result") == NULL);
    an_jdoc_free(d);
    return code;
}

typedef int (*norm_fn)(const char *, char *, size_t);

static int same(norm_fn f, const char *in, const char *want)
{
    char o[64];
    int rc = f(in, o, sizeof(o));
    int ok = want ? rc == 0 && strcmp(o, want) == 0 : rc != 0;
    if (!ok) fprintf(stderr, "path %s gave %s\n", in ? in : "(null)", rc == 0 ? o : "an error");
    return ok;
}

static void test_paths(void)
{
    norm_fn px = an_path_normalize_posix, win = an_path_normalize_windows;
    CHECK(same(px, "/a/b/../c", "/a/c"));
    CHECK(same(px, "/a//b/./c/", "/a/b/c"));
    CHECK(same(px, "/", "/"));
    CHECK(same(px, "/..", "/"));
    CHECK(same(px, "/../../x", "/x"));
    CHECK(same(px, "/a/b/../../../etc/passwd", "/etc/passwd"));
    CHECK(same(px, "/a/..b/c", "/a/..b/c")); /* not a ".." component */
    CHECK(same(px, "/a\\b", "/a\\b"));       /* a backslash is a letter like any other here */
    CHECK(same(px, "relative/path", NULL));
    CHECK(same(px, "C:/x", NULL));
    CHECK(same(px, "", NULL));
    CHECK(same(px, NULL, NULL));
    char small[6];
    CHECK(px("/abcd", small, sizeof(small)) == 0 && strcmp(small, "/abcd") == 0);
    CHECK(px("/abcde", small, sizeof(small)) != 0); /* does not fit */
    CHECK(px("/ab/cd", small, sizeof(small)) != 0);

    CHECK(same(win, "C:/a/b", "C:/a/b"));
    CHECK(same(win, "d:\\a\\\\b\\.\\c\\", "D:/a/b/c"));
    CHECK(same(win, "C:\\", "C:/"));
    CHECK(same(win, "C:/..", "C:/"));
    CHECK(same(win, "C:/a/../../../b", "C:/b"));
    CHECK(same(win, "C:\\a/..\\b", "C:/b"));
    CHECK(same(win, "C:/a/..b", "C:/a/..b"));
    CHECK(same(win, "C:/Program Files/x.y.txt", "C:/Program Files/x.y.txt"));
    CHECK(same(win, "C:/console/com/com10/lpt/null.txt/xcon", "C:/console/com/com10/lpt/null.txt/xcon"));
    static const char *const REFUSED[] = {
        "", "a", "C", "C:", "C:x", "/x", "\\x", "1:/x",                                 /* not absolute */
        "\\\\server\\share\\x", "//server/share/x", "\\\\?\\C:\\x", "\\\\.\\C:", "//?/C:/x", /* network and device paths */
        "C:/a:b", "C:/a.txt::$DATA", "C:/a/C:/b",                                       /* alternate streams */
        "C:/a.", "C:/a. ", "C:/a /b", "C:/a./b", "C:/.../b",                           /* dropped by Windows */
        "C:/a*", "C:/a?", "C:/a|b", "C:/<a", "C:/a>", "C:/\"a", "C:/a\x01", "C:/a\tb", /* cannot be in a name */
        "C:/nul", "C:/NUL.txt", "C:/x/Con", "C:/con .txt", "C:/aux/x", "C:/com1", "C:/LPT9.log", "C:/com\xC2\xB9",
        "C:/conin$", "C:/CONOUT$",
    };
    for (size_t i = 0; i < sizeof(REFUSED) / sizeof(REFUSED[0]); i++) CHECK(same(win, REFUSED[i], NULL));
    CHECK(same(win, NULL, NULL));
    CHECK(win("C:/ab", small, sizeof(small)) == 0 && strcmp(small, "C:/ab") == 0);
    CHECK(win("C:/abc", small, sizeof(small)) != 0);

    /* the one tools use is this platform's */
    CHECK(same(an_path_normalize, ROOT "/a/../b", ROOT "/b"));
#if defined(_WIN32)
    CHECK(same(an_path_normalize, "/a", NULL));
    /* file names here ignore case, beyond ASCII too, and only whole components count */
    CHECK(an_path_within("C:/Docs", "C:/DOCS/a") == 7 && an_path_within("C:/", "C:/x") == 3);
    CHECK(an_path_within("C:/\xC3\xA9t\xC3\xA9", "C:/\xC3\x89T\xC3\x89/a") > 0);
    CHECK(an_path_within("C:/Docs", "C:/Docs2") == -1 && an_path_within("C:/Docs", "C:/Doc") == -1);
    CHECK(an_path_within("C:/Docs", "D:/Docs") == -1);
#else
    CHECK(same(an_path_normalize, "C:/a", NULL));
    CHECK(an_path_within("/docs", "/docs/a") == 5 && an_path_within("/docs", "/DOCS/a") == -1);
    CHECK(an_path_within("/", "/x") == 1 && an_path_within("/docs", "/docs2") == -1);
#endif
}

static void test_policy(void)
{
    static an_policy_set p;
    const char *json =
        "{\"agents\":["
        "{\"name\":\"assistant\",\"grants\":["
        "{\"capability\":\"caps.read\",\"effect\":\"allow\"},"
        "{\"capability\":\"infer.*\",\"effect\":\"allow\"},"
        "{\"capability\":\"infer.run\",\"effect\":\"ask\"},"
        "{\"capability\":\"fs.read\",\"scope\":\"" ROOT "/home/u/docs\",\"effect\":\"allow\"},"
        "{\"capability\":\"fs.read\",\"scope\":\"" ROOT "/home/u/docs/private\",\"effect\":\"deny\"}]},"
        "{\"name\":\"root\",\"grants\":["
        "{\"capability\":\"*\",\"effect\":\"allow\"},"
        "{\"capability\":\"fs.read\",\"scope\":\"" ROOT "/etc\",\"effect\":\"deny\"}]},"
        "{\"name\":\"tie1\",\"grants\":[{\"capability\":\"x.y\",\"effect\":\"allow\"},{\"capability\":\"x.y\",\"effect\":\"deny\"}]},"
        "{\"name\":\"tie2\",\"grants\":[{\"capability\":\"x.y\",\"effect\":\"deny\"},{\"capability\":\"x.y\",\"effect\":\"allow\"}]},"
        "{\"name\":\"nobody\",\"grants\":[]}]}";
    CHECK(load_policy(json, &p) == 0);
    CHECK(p.n_agents == 5 && p.agents[0].n_grants == 5);

    CHECK(an_policy_decide(&p, "assistant", "caps.read", NULL) == AN_ALLOW);
    CHECK(an_policy_decide(&p, "assistant", "infer.plan", "") == AN_ALLOW);  /* through infer.* */
    CHECK(an_policy_decide(&p, "assistant", "infer.run", "") == AN_ASK);     /* exact beats wildcard */
    CHECK(an_policy_decide(&p, "assistant", "infer", "") == AN_DENY);        /* "infer.*" needs a suffix */
    CHECK(an_policy_decide(&p, "assistant", "inferx.run", "") == AN_DENY);
    CHECK(an_policy_decide(&p, "assistant", "fs.read", ROOT "/home/u/docs") == AN_ALLOW);
    CHECK(an_policy_decide(&p, "assistant", "fs.read", ROOT "/home/u/docs/a/b.txt") == AN_ALLOW);
    CHECK(an_policy_decide(&p, "assistant", "fs.read", ROOT "/home/u/docs/private") == AN_DENY);
    CHECK(an_policy_decide(&p, "assistant", "fs.read", ROOT "/home/u/docs/private/k") == AN_DENY);   /* longer scope wins */
    CHECK(an_policy_decide(&p, "assistant", "fs.read", ROOT "/home/u/docs/private2") == AN_ALLOW);   /* a different folder */
    CHECK(an_policy_decide(&p, "assistant", "fs.read", ROOT "/home/u/docsx/a") == AN_DENY);          /* prefix, not parent */
    CHECK(an_policy_decide(&p, "assistant", "fs.read", ROOT "/home/u") == AN_DENY);
    CHECK(an_policy_decide(&p, "assistant", "fs.read", "") == AN_DENY);  /* path grants need a path */
    CHECK(an_policy_decide(&p, "assistant", "fs.write", ROOT "/home/u/docs/a") == AN_DENY);
    CHECK(an_policy_decide(&p, "root", "anything.at.all", "") == AN_ALLOW);
    CHECK(an_policy_decide(&p, "root", "fs.read", ROOT "/home/u/x") == AN_ALLOW);
    CHECK(an_policy_decide(&p, "root", "fs.read", ROOT "/etc/passwd") == AN_DENY);
    CHECK(an_policy_decide(&p, "root", "fs.read", ROOT "/etcetera") == AN_ALLOW);
    CHECK(an_policy_decide(&p, "tie1", "x.y", "") == AN_DENY); /* equally specific: strictest wins, */
    CHECK(an_policy_decide(&p, "tie2", "x.y", "") == AN_DENY); /* whatever the order */
    CHECK(an_policy_decide(&p, "nobody", "caps.read", "") == AN_DENY);
    CHECK(an_policy_decide(&p, "stranger", "caps.read", "") == AN_DENY);
    CHECK(an_policy_decide(NULL, "assistant", "caps.read", "") == AN_DENY);
    CHECK(an_policy_decide(&p, NULL, "caps.read", "") == AN_DENY);

    /* scopes are normalised when the policy is loaded */
    CHECK(load_policy("{\"agents\":[{\"name\":\"a\",\"grants\":[{\"capability\":\"fs.read\",\"scope\":\"" ROOT "/x/y/../z/\",\"effect\":\"allow\"}]}]}", &p) == 0);
    CHECK(strcmp(p.agents[0].grants[0].scope, ROOT "/x/z") == 0);
    CHECK(an_policy_decide(&p, "a", "fs.read", ROOT "/x/z/f") == AN_ALLOW && an_policy_decide(&p, "a", "fs.read", ROOT "/x/y/f") == AN_DENY);
    /* a grant on "/" covers every path */
    CHECK(load_policy("{\"agents\":[{\"name\":\"a\",\"grants\":[{\"capability\":\"fs.read\",\"scope\":\"" ROOT "/\",\"effect\":\"allow\"}]}]}", &p) == 0);
    CHECK(an_policy_decide(&p, "a", "fs.read", ROOT "/any/where") == AN_ALLOW && an_policy_decide(&p, "a", "fs.read", "") == AN_DENY);

    /* malformed policies are refused */
    CHECK(load_policy("{}", &p) != 0);
    CHECK(load_policy("{\"agents\":[{\"grants\":[]}]}", &p) != 0);                                                     /* no name */
    CHECK(load_policy("{\"agents\":[{\"name\":\"a\"}]}", &p) != 0);                                                    /* no grants */
    CHECK(load_policy("{\"agents\":[{\"name\":\"a\",\"grants\":[{\"capability\":\"x\"}]}]}", &p) != 0);                /* no effect */
    CHECK(load_policy("{\"agents\":[{\"name\":\"a\",\"grants\":[{\"capability\":\"x\",\"effect\":\"maybe\"}]}]}", &p) != 0);
    CHECK(load_policy("{\"agents\":[{\"name\":\"a\",\"grants\":[{\"capability\":\"X Y\",\"effect\":\"allow\"}]}]}", &p) != 0);
    CHECK(load_policy("{\"agents\":[{\"name\":\"a\",\"grants\":[{\"capability\":\"fs.read\",\"scope\":\"docs\",\"effect\":\"allow\"}]}]}", &p) != 0);
    CHECK(load_policy("{\"agents\":[{\"name\":\"a\",\"grants\":[]},{\"name\":\"a\",\"grants\":[]}]}", &p) != 0);       /* duplicate */

    /* A slip in a grant must never widen it. Each of these once loaded as a
     * grant for every path, or as a deny that matched nothing. */
#define GRANT(g) "{\"agents\":[{\"name\":\"a\",\"grants\":[{\"capability\":\"*\",\"effect\":\"allow\"},{" g "}]}]}"
#define FS "\"capability\":\"fs.read\",\"effect\":\"allow\""
    static const char *const SLIPS[] = {
        GRANT(FS ",\"scope\":[\"/home\"]"),
        GRANT(FS ",\"scope\":{\"path\":\"/home\"}"),
        GRANT(FS ",\"scope\":null"),
        GRANT(FS ",\"scope\":true"),
        GRANT(FS ",\"scope\":5"),
        GRANT(FS ",\"scope\":\"\""),
        GRANT(FS ",\"scop\":\"/home\""),
        GRANT(FS ",\"Scope\":\"/home\""),
        GRANT(FS ",\"scopes\":[\"/home\"]"),
        GRANT(FS ",\"scope\":\"" ROOT "/home\",\"scope\":\"" ROOT "/\""),
        GRANT("\"capability\":\"fs*\",\"effect\":\"deny\""),
        GRANT("\"capability\":\"fs.r*\",\"effect\":\"deny\""),
        GRANT("\"capability\":\"*.read\",\"effect\":\"deny\""),
        GRANT("\"capability\":\"fs.*.x\",\"effect\":\"deny\""),
        GRANT("\"capability\":\"**\",\"effect\":\"deny\""),
        GRANT("\"capability\":\".*\",\"effect\":\"deny\""),
        "{\"agents\":[{\"name\":\"a\",\"grants\":[],\"grant\":[]}]}",
        "{\"agents\":[{\"name\":\"a\",\"grants\":[]}],\"agent\":[]}",
        "{\"agents\":[],\"agents\":[]}",
    };
    for (size_t i = 0; i < sizeof(SLIPS) / sizeof(SLIPS[0]); i++) {
        int refused = load_policy(SLIPS[i], &p) != 0;
        if (!refused) fprintf(stderr, "accepted: %s\n", SLIPS[i]);
        CHECK(refused);
        /* the good grant before the bad one is not left behind either */
        CHECK(p.n_agents == 0 && an_policy_decide(&p, "a", "fs.read", ROOT "/etc/passwd") == AN_DENY);
    }
    /* nor is a good agent before a bad one */
    CHECK(load_policy("{\"agents\":[{\"name\":\"a\",\"grants\":[{\"capability\":\"*\",\"effect\":\"allow\"}]},{\"name\":\"b\"}]}", &p) != 0);
    CHECK(p.n_agents == 0 && an_policy_decide(&p, "a", "fs.read", ROOT "/etc/passwd") == AN_DENY);
    /* the forms next to them still load and still work */
    CHECK(load_policy(GRANT("\"capability\":\"fs.*\",\"effect\":\"deny\""), &p) == 0);
    CHECK(an_policy_decide(&p, "a", "fs.read", ROOT "/x") == AN_DENY && an_policy_decide(&p, "a", "caps.read", "") == AN_ALLOW);
    CHECK(load_policy(GRANT("\"capability\":\"fs.read.*\",\"effect\":\"deny\""), &p) == 0);
    CHECK(load_policy(GRANT(FS), &p) == 0); /* no scope key: any path, on purpose */
    CHECK(an_policy_decide(&p, "a", "fs.read", ROOT "/any") == AN_ALLOW);
#undef FS
#undef GRANT
}

static int write_file(const char *path, const char *data, size_t n)
{
    FILE *f = fopen(path, "wb");
    if (!f) return -1;
    size_t w = fwrite(data, 1, n, f);
    return fclose(f) == 0 && w == n ? 0 : -1;
}

static char g_root[512]; /* an empty folder for this run, links followed */

static const char *in_root(const char *rel)
{
    static char p[4][1024];
    static int next;
    next = (next + 1) % 4;
    snprintf(p[next], sizeof(p[next]), "%s/%s", g_root, rel);
    return p[next];
}

static int put(const char *rel, const char *data) { return write_file(in_root(rel), data, strlen(data)); }

#if defined(_WIN32)
static int make_dir(const char *rel) { return CreateDirectoryA(in_root(rel), NULL) ? 0 : -1; }
static int drop_link(const char *rel) { return RemoveDirectoryA(in_root(rel)) ? 0 : -1; }
/* A junction: what an ordinary user can make without special rights. */
static int link_dir(const char *rel, const char *target)
{
    char cmd[2400], a[1024], b[1024];
    snprintf(a, sizeof(a), "%s", in_root(rel));
    snprintf(b, sizeof(b), "%s", in_root(target));
    for (char *c = a; *c; c++) if (*c == '/') *c = '\\';
    for (char *c = b; *c; c++) if (*c == '/') *c = '\\';
    snprintf(cmd, sizeof(cmd), "cmd /c mklink /J \"%s\" \"%s\" >nul", a, b);
    return system(cmd) == 0 ? 0 : -1;
}
static int make_root(void)
{
    char tmp[300], raw[400];
    DWORD n = GetTempPathA(sizeof(tmp), tmp);
    if (n == 0 || n >= sizeof(tmp)) return -1;
    snprintf(raw, sizeof(raw), "%smediatoros-test-%lu", tmp, (unsigned long)GetCurrentProcessId());
    if (!CreateDirectoryA(raw, NULL)) return -1;
    char norm[400];
    return an_path_normalize(raw, norm, sizeof(norm)) == 0 && an_fs_resolve(norm, g_root, sizeof(g_root)) == 0 ? 0 : -1;
}
static void remove_root(void)
{
    char cmd[700], a[512];
    snprintf(a, sizeof(a), "%s", g_root);
    for (char *c = a; *c; c++) if (*c == '/') *c = '\\';
    snprintf(cmd, sizeof(cmd), "cmd /c rd /s /q \"%s\"", a); /* removes junctions, not what they lead to */
    if (strstr(a, "mediatoros-test-")) CHECK(system(cmd) == 0);
}
#else
static int make_dir(const char *rel) { return mkdir(in_root(rel), 0700); }
static int drop_link(const char *rel) { return unlink(in_root(rel)); }
static int link_dir(const char *rel, const char *target) { return symlink(in_root(target), in_root(rel)); }
static int make_root(void)
{
    char tmpl[] = "/tmp/mediatoros-test-XXXXXX";
    char *made = mkdtemp(tmpl);
    return made && an_fs_resolve(made, g_root, sizeof(g_root)) == 0 ? 0 : -1; /* /tmp may itself be a link */
}
static void remove_root(void)
{
    char cmd[700];
    snprintf(cmd, sizeof(cmd), "rm -rf '%s'", g_root); /* removes links, not what they lead to */
    if (strstr(g_root, "mediatoros-test-")) CHECK(system(cmd) == 0);
}
#endif

/* Links in the policy itself, and paths that change after the check. */
static void test_linked_scopes(void)
{
    static an_policy_set p;
    char err[300], json[3000];
    an_sb res;
    an_sb_init(&res);
    CHECK(make_dir("real") == 0 && make_dir("real/sub") == 0 && make_dir("other") == 0 && make_dir("area") == 0);
    CHECK(put("real/f.txt", "inside") == 0 && put("other/f.txt", "elsewhere") == 0 && put("area/f.txt", "denied area") == 0);
    CHECK(link_dir("alias", "real") == 0 && link_dir("noentry", "area") == 0);
    snprintf(json, sizeof(json),
             "{\"agents\":[{\"name\":\"l\",\"grants\":["
             "{\"capability\":\"fs.read\",\"scope\":\"%s/alias\",\"effect\":\"allow\"}]},"
             "{\"name\":\"later\",\"grants\":["
             "{\"capability\":\"fs.read\",\"scope\":\"%s/alias/new\",\"effect\":\"allow\"}]},"
             "{\"name\":\"d\",\"grants\":["
             "{\"capability\":\"fs.read\",\"scope\":\"%s\",\"effect\":\"allow\"},"
             "{\"capability\":\"fs.read\",\"scope\":\"%s/noentry\",\"effect\":\"deny\"}]}]}",
             g_root, g_root, g_root, g_root);
    CHECK(load_policy(json, &p) == 0);
    an_toolbox tb;
    an_toolbox_init(&tb, &p, "l", NULL);
    tb.audit = audit_sink;
#define READ(rel) (snprintf(json, sizeof(json), "{\"path\":\"%s\"}", in_root(rel)), json)
    /* before the links in it are followed, a grant on a link covers nothing */
    CHECK(call(&tb, "fs.read_text", READ("alias/f.txt"), &res, "deny") == AN_CALL_DENIED);
    CHECK(an_policy_resolve(&p, err, sizeof(err)) == 0);
    CHECK(call(&tb, "fs.read_text", READ("alias/f.txt"), &res, "allow") == AN_CALL_OK && strstr(res.buf, "inside"));
    { /* a full disk: what cannot be written to the log is not answered, and nothing after it is */
        int lines = g_audit_lines;
        an_jdoc *d = an_json_parse(json, strlen(json), NULL, 0); /* the same request once more */
        CHECK(d != NULL);
        g_audit_full = 1;
        an_sb_clear(&res);
        CHECK(an_toolbox_call(&tb, "fs.read_text", an_jdoc_root(d), &res, err, sizeof(err)) == AN_CALL_FAILED);
        CHECK(res.len == 0 && strstr(err, "audit log") && tb.audit_lost); /* the file's text stays in */
        g_audit_full = 0; /* room again: the gap in the log is still there, so it stays shut */
        CHECK(an_toolbox_call(&tb, "fs.read_text", an_jdoc_root(d), &res, err, sizeof(err)) == AN_CALL_FAILED && res.len == 0);
        CHECK(g_audit_lines == lines);
        tb.audit_lost = 0, g_audit_full = 1; /* a refusal that is not in the log is not given either */
        CHECK(an_toolbox_call(&tb, "no.such", NULL, &res, err, sizeof(err)) == AN_CALL_FAILED && strstr(err, "audit log"));
        tb.audit_lost = 0, g_audit_full = 0; /* as after starting it again */
        CHECK(an_toolbox_call(&tb, "fs.read_text", an_jdoc_root(d), &res, err, sizeof(err)) == AN_CALL_OK && strstr(res.buf, "inside"));
        CHECK(g_audit_lines == lines + 1);
        an_jdoc_free(d);
    }
    CHECK(call(&tb, "fs.read_text", READ("real/f.txt"), &res, "allow") == AN_CALL_OK); /* the name the reply gives works too */
    CHECK(call(&tb, "fs.read_text", READ("other/f.txt"), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("alias/../other/f.txt"), &res, "deny") == AN_CALL_DENIED);
    /* a folder made after the daemon started, under a link */
    tb.agent = "later";
    CHECK(make_dir("real/new") == 0 && put("real/new/f.txt", "new") == 0);
    CHECK(call(&tb, "fs.read_text", READ("alias/new/f.txt"), &res, "allow") == AN_CALL_OK);
    CHECK(call(&tb, "fs.read_text", READ("alias/f.txt"), &res, "deny") == AN_CALL_DENIED);
    /* a deny on a link also covers the folder it leads to, by any name */
    tb.agent = "d";
    CHECK(call(&tb, "fs.read_text", READ("noentry/f.txt"), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("area/f.txt"), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("real/f.txt"), &res, "allow") == AN_CALL_OK);

    /* the link is pointed somewhere else afterwards: the grant does not follow */
    CHECK(drop_link("alias") == 0 && link_dir("alias", "other") == 0);
    tb.agent = "l";
    CHECK(call(&tb, "fs.read_text", READ("alias/f.txt"), &res, "deny") == AN_CALL_DENIED);
    CHECK(res.len == 0);

    /* a missing file behind a link out of the grant is denied like a present
     * one, so the answer does not say which files exist there */
    CHECK(link_dir("real/out", "other") == 0);
    CHECK(call(&tb, "fs.read_text", READ("real/out/f.txt"), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("real/out/missing.txt"), &res, "deny") == AN_CALL_DENIED);

    /* the reader itself refuses a path with a link in it: this is what holds
     * if a folder is swapped between the check and the read */
    char buf[64];
    size_t n = 0;
    int more = 0;
    CHECK(an_fs_read(in_root("other/f.txt"), NULL, buf, sizeof(buf), &n, &more, err, sizeof(err)) == 0 && n == 9 && !more);
    CHECK(an_fs_read(in_root("alias/f.txt"), NULL, buf, sizeof(buf), &n, &more, err, sizeof(err)) != 0 && n == 0);
    CHECK(an_fs_read(in_root("other/f.txt"), NULL, buf, 9, &n, &more, err, sizeof(err)) == 0 && n == 9 && !more); /* exactly full */
    CHECK(an_fs_read(in_root("other/f.txt"), NULL, buf, 8, &n, &more, err, sizeof(err)) == 0 && n == 8 && more);
    an_sb_free(&res);
}

/* One file or folder with several names, none of them a link. Windows has one
 * name for a folder, so this is about the others. */
#if !defined(_WIN32)
static void test_other_names(void)
{
    static an_policy_set p;
    char err[300], json[3000], buf[64];
    size_t n;
    int more;
    an_sb res;
    an_toolbox tb;
    an_sb_init(&res);
    CHECK(make_dir("vault") == 0 && make_dir("vault/pub") == 0 && make_dir("quiet") == 0 && make_dir("m1") == 0 &&
          make_dir("m2") == 0 && make_dir("m3") == 0);
    CHECK(put("vault/f.txt", "secret") == 0 && put("vault/pub/f.txt", "public") == 0 && put("quiet/f.txt", "quiet") == 0 &&
          put("one.txt", "secret") == 0 && put("plain.txt", "plain") == 0);
#define G(sub, eff) "{\"capability\":\"fs.read\",\"scope\":\"%s" sub "\",\"effect\":\"" eff "\"}"
    snprintf(json, sizeof(json),
             "{\"agents\":[{\"name\":\"n\",\"grants\":[" G("", "allow") "," G("/vault", "deny") "," G("/vault/pub", "allow") ","
             G("/quiet", "ask") "," G("/one.txt", "deny") "," G("/later", "deny") "]}]}", g_root, g_root, g_root, g_root, g_root, g_root);
#undef G
    CHECK(load_policy(json, &p) == 0 && an_policy_resolve(&p, err, sizeof(err)) == 0);
    an_toolbox_init(&tb, &p, "n", NULL);
    tb.audit = audit_sink;

    { /* a new log is for its owner alone: it names every path that was asked for */
        struct stat st;
        mode_t before = umask(0); /* whatever this user's default is */
        FILE *f = an_fopen_log(in_root("audit.jsonl"));
        umask(before);
        CHECK(f && fputs("{}\n", f) >= 0 && fclose(f) == 0);
        CHECK(stat(in_root("audit.jsonl"), &st) == 0 && (st.st_mode & 0777) == 0600 && st.st_size == 3);
        f = an_fopen_log(in_root("audit.jsonl")); /* and one that is there is added to */
        CHECK(f && fputs("{}\n", f) >= 0 && fclose(f) == 0);
        CHECK(stat(in_root("audit.jsonl"), &st) == 0 && st.st_size == 6 && unlink(in_root("audit.jsonl")) == 0);
    }

    /* a denied file under a second name of its own */
    char a[512];
    snprintf(a, sizeof(a), "%s", in_root("one.txt"));
    CHECK(link(a, in_root("hard.txt")) == 0);
    CHECK(call(&tb, "fs.read_text", READ("one.txt"), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("hard.txt"), &res, "deny") == AN_CALL_DENIED && res.len == 0);
    CHECK(call(&tb, "fs.read_text", READ("plain.txt"), &res, "allow") == AN_CALL_OK);
    CHECK(call(&tb, "fs.read_text", READ("vault/pub/f.txt"), &res, "allow") == AN_CALL_OK);
    /* a denied file that was not there yet when the daemon started */
    snprintf(a, sizeof(a), "%s", in_root("plain.txt"));
    CHECK(link(a, in_root("later")) == 0);
    CHECK(call(&tb, "fs.read_text", READ("plain.txt"), &res, "deny") == AN_CALL_DENIED);
    CHECK(unlink(in_root("later")) == 0);
    /* a denied link that is pointed elsewhere: where it led, under a second
     * name, and where it leads now */
    CHECK(put("w1.txt", "was") == 0 && put("w2.txt", "is") == 0);
    snprintf(a, sizeof(a), "%s", in_root("w1.txt"));
    CHECK(link(a, in_root("w1b.txt")) == 0 && link_dir("moved", "w1.txt") == 0);
    snprintf(json, sizeof(json),
             "{\"agents\":[{\"name\":\"n\",\"grants\":[{\"capability\":\"fs.read\",\"scope\":\"%s\",\"effect\":\"allow\"},"
             "{\"capability\":\"fs.read\",\"scope\":\"%s/moved\",\"effect\":\"deny\"}]}]}", g_root, g_root);
    static an_policy_set moved;
    CHECK(load_policy(json, &moved) == 0 && an_policy_resolve(&moved, err, sizeof(err)) == 0);
    tb.policy = &moved;
    CHECK(call(&tb, "fs.read_text", READ("w1b.txt"), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("w2.txt"), &res, "allow") == AN_CALL_OK);
    CHECK(drop_link("moved") == 0 && link_dir("moved", "w2.txt") == 0);
    CHECK(call(&tb, "fs.read_text", READ("w1b.txt"), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("w2.txt"), &res, "deny") == AN_CALL_DENIED);
    tb.policy = &p;

    /* the reader takes the file that was checked, not one put in its place */
    an_fs_node nodes[64];
    int k = an_fs_chain(in_root("plain.txt"), nodes, 64);
    CHECK(k >= 3 && nodes[0].len == 1 && nodes[k - 1].len == strlen(in_root("plain.txt")) && nodes[k - 2].len == strlen(g_root));
    CHECK(an_fs_read(in_root("plain.txt"), &nodes[k - 1], buf, sizeof(buf), &n, &more, err, sizeof(err)) == 0 && n == 5);
    CHECK(put("plain2.txt", "other") == 0);
    snprintf(a, sizeof(a), "%s", in_root("plain2.txt"));
    CHECK(rename(a, in_root("plain.txt")) == 0);
    CHECK(an_fs_read(in_root("plain.txt"), &nodes[k - 1], buf, sizeof(buf), &n, &more, err, sizeof(err)) != 0 && strstr(err, "replaced"));
    CHECK(an_fs_chain(in_root("no/such"), nodes, 64) == k - 1 && an_fs_chain(g_root, nodes, 1) == -1);
    CHECK(an_fs_chain("/", nodes, 4) == 1 && nodes[0].len == 1);

#if defined(__linux__)
    /* folders mounted in a second place, which takes a namespace of our own */
    fflush(stdout);
    pid_t child = fork();
    if (child == 0) {
        t_failures = 0;
        if (unshare(CLONE_NEWNS) != 0 && unshare(CLONE_NEWUSER | CLONE_NEWNS) != 0) _exit(77);
        if (mount("none", "/", NULL, MS_REC | MS_PRIVATE, NULL) != 0) _exit(77);
        static const char *const PAIRS[3][2] = {{"vault", "m1"}, {"quiet", "m2"}, {"", "m3"}};
        for (int i = 0; i < 3; i++) {
            snprintf(a, sizeof(a), "%s%s%s", g_root, PAIRS[i][0][0] ? "/" : "", PAIRS[i][0]);
            if (mount(a, in_root(PAIRS[i][1]), NULL, MS_BIND, NULL) != 0) _exit(77);
        }
        CHECK(call(&tb, "fs.read_text", READ("m1/f.txt"), &res, "deny") == AN_CALL_DENIED && res.len == 0);
        CHECK(call(&tb, "fs.read_text", READ("m2/f.txt"), &res, "ask") == AN_CALL_NEEDS_APPROVAL && res.len == 0);
        CHECK(call(&tb, "fs.read_text", READ("m3/vault/f.txt"), &res, "deny") == AN_CALL_DENIED);
        CHECK(call(&tb, "fs.read_text", READ("m3/plain.txt"), &res, "allow") == AN_CALL_OK);
        CHECK(call(&tb, "fs.read_text", READ("m1/pub/f.txt"), &res, "allow") == AN_CALL_OK);
        _exit(t_failures ? 1 : 0);
    }
    int st = 0;
    CHECK(child > 0 && waitpid(child, &st, 0) == child && WIFEXITED(st));
    if (WEXITSTATUS(st) == 77) printf("tools: could not mount, so folders with two places were not tested\n");
    else CHECK(WEXITSTATUS(st) == 0);
#endif
    an_sb_free(&res);
}
#endif
#undef READ

/* A grant that no tool will ever ask about is a mistake, not a policy. */
static void test_policy_against_tools(void)
{
    static an_policy_set p;
    char err[300];
    an_toolbox tb;
    an_toolbox_init(&tb, &p, "a", NULL);
#define ONE(g) "{\"agents\":[{\"name\":\"a\",\"grants\":[{" g "}]}]}"
    static const struct {
        const char *json;
        int ok;
    } CASES[] = {
        {ONE("\"capability\":\"fs.read\",\"effect\":\"deny\""), 1},
        {ONE("\"capability\":\"fs.*\",\"scope\":\"" ROOT "/x\",\"effect\":\"deny\""), 1},
        {ONE("\"capability\":\"*\",\"scope\":\"" ROOT "/x\",\"effect\":\"allow\""), 1},
        {ONE("\"capability\":\"infer.*\",\"effect\":\"ask\""), 1},
        {ONE("\"capability\":\"fs.raed\",\"effect\":\"deny\""), 0},
        {ONE("\"capability\":\"fs\",\"effect\":\"deny\""), 0},
        {ONE("\"capability\":\"fs.read.*\",\"effect\":\"deny\""), 0},
        {ONE("\"capability\":\"infre.*\",\"effect\":\"deny\""), 0},
        {ONE("\"capability\":\"infer.run\",\"scope\":\"" ROOT "/x\",\"effect\":\"deny\""), 0}, /* never asked with a path */
    };
#undef ONE
    for (size_t i = 0; i < sizeof(CASES) / sizeof(CASES[0]); i++) {
        CHECK(load_policy(CASES[i].json, &p) == 0);
        int ok = an_toolbox_check_policy(&tb, err, sizeof(err)) == 0;
        if (ok != CASES[i].ok) fprintf(stderr, "policy check gave %d for %s\n", ok, CASES[i].json);
        CHECK(ok == CASES[i].ok);
    }
}

static void test_toolbox_and_rpc(void)
{
    char err[200];
    an_system sys;
    CHECK(an_profile_get("laptop-unified", &sys, err, sizeof(err)) == 0);

    const char *root = g_root;
    char json[4096];
    snprintf(json, sizeof(json),
             "{\"agents\":["
             "{\"name\":\"assistant\",\"grants\":["
             "{\"capability\":\"caps.read\",\"effect\":\"allow\"},"
             "{\"capability\":\"infer.plan\",\"effect\":\"allow\"},"
             "{\"capability\":\"infer.run\",\"effect\":\"ask\"},"
             "{\"capability\":\"fs.read\",\"scope\":\"%s/docs\",\"effect\":\"allow\"},"
             "{\"capability\":\"fs.read\",\"scope\":\"%s/docs/private\",\"effect\":\"deny\"}]},"
             "{\"name\":\"runner\",\"grants\":[{\"capability\":\"infer.run\",\"effect\":\"allow\"}]}]}",
             root, root);
    CHECK(load_policy(json, &g_policy) == 0);

    an_toolbox tb;
    an_toolbox_init(&tb, &g_policy, "assistant", &sys);
    tb.audit = audit_sink;
    an_sb res;
    an_sb_init(&res);

    /* tools without a path */
    CHECK(call(&tb, "caps.list", NULL, &res, "allow") == AN_CALL_OK);
    {
        an_jdoc *d = an_json_parse(res.buf, res.len, NULL, 0);
        CHECK(d && an_json_get(an_jdoc_root(d), "devices") && an_json_get(an_jdoc_root(d), "devices")->u.arr.n == 3);
        an_jdoc_free(d);
    }
    CHECK(call(&tb, "caps.list", "{}", &res, "allow") == AN_CALL_OK);
    CHECK(call(&tb, "caps.list", "{\"x\":1}", &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "caps.list", "[1]", &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "no.such.tool", "{}", &res, "unknown_tool") == AN_CALL_UNKNOWN_TOOL);

    CHECK(call(&tb, "plan.place", "{\"model\":\"chat-8b-q4\",\"n_prompt\":800,\"n_out\":200}", &res, "allow") == AN_CALL_OK);
    {
        an_jdoc *d = an_json_parse(res.buf, res.len, NULL, 0);
        const an_json *r = d ? an_jdoc_root(d) : NULL;
        const an_json *pl = an_json_get(r, "placements"), *rej = an_json_get(r, "rejected");
        CHECK(pl && pl->type == AN_J_ARR && pl->u.arr.n == 4); /* cpu and gpu, alone or split */
        if (pl && pl->u.arr.n) CHECK(strcmp(an_json_str(an_json_get(pl->u.arr.items[0], "decode_dev"), ""), "gpu0") == 0);
        CHECK(rej && rej->u.arr.n == 1); /* the NPU has no fixed-shape export to run */
        if (rej && rej->u.arr.n) CHECK(strcmp(an_json_str(an_json_get(rej->u.arr.items[0], "device"), ""), "npu0") == 0);
        an_jdoc_free(d);
    }
    CHECK(call(&tb, "plan.place", "{\"model\":\"chat-8b-q4\",\"n_prompt\":800}", &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "plan.place", "{\"model\":5,\"n_prompt\":800,\"n_out\":1}", &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "plan.place", "{\"model\":\"chat-8b-q4\",\"n_prompt\":1.5,\"n_out\":1}", &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "plan.place", "{\"model\":\"chat-8b-q4\",\"n_prompt\":1,\"n_out\":1,\"n_out\":2}", &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "plan.place", "{\"model\":\"nope\",\"n_prompt\":1,\"n_out\":1}", &res, "allow") == AN_CALL_FAILED);
    CHECK(call(&tb, "plan.place", "{\"model\":\"chat-8b-q4\",\"n_prompt\":0,\"n_out\":1}", &res, "allow") == AN_CALL_FAILED);

    { /* a probed machine does not know its power use: no ranking by energy */
        an_system dark = sys;
        dark.dev[0].power_active_w = 0;
        CHECK(call(&tb, "plan.place", "{\"model\":\"chat-8b-q4\",\"n_prompt\":1,\"n_out\":1,\"objective\":\"energy\"}", &res, "allow") == AN_CALL_OK);
        tb.ctx.system = &dark;
        CHECK(call(&tb, "plan.place", "{\"model\":\"chat-8b-q4\",\"n_prompt\":1,\"n_out\":1,\"objective\":\"energy\"}", &res, "allow") == AN_CALL_FAILED);
        CHECK(call(&tb, "plan.place", "{\"model\":\"chat-8b-q4\",\"n_prompt\":1,\"n_out\":1}", &res, "allow") == AN_CALL_OK);
        tb.ctx.system = &sys;
    }

    /* "ask" stops the call; a different agent with a plain grant may run it */
    an_ref_cfg cfg = {64, 32, 2, 4, 64};
    an_ref_model *model = an_ref_model_create(&cfg, 5, err, sizeof(err));
    CHECK(model != NULL);
    tb.ctx.backend = &AN_BACKEND_REF;
    tb.ctx.model = model;
    CHECK(call(&tb, "infer.generate", "{\"tokens\":[1,2,3],\"n_out\":4}", &res, "ask") == AN_CALL_NEEDS_APPROVAL);
    CHECK(res.len == 0); /* nothing ran, nothing leaked */
    int use[3] = {0, 0, 0}; /* started, ended, out of order */
    tb.ctx.in_use = on_use;
    tb.ctx.in_use_user = use;
    CHECK(call(&tb, "infer.generate", "{\"tokens\":[1,2,3],\"n_out\":4}", &res, "ask") == AN_CALL_NEEDS_APPROVAL && use[0] == 0);
    tb.agent = "runner";
    CHECK(call(&tb, "infer.generate", "{\"tokens\":[1,2,3],\"n_out\":4}", &res, "allow") == AN_CALL_OK);
    CHECK(use[0] == 1 && use[1] == 1 && use[2] == 0);
    tb.ctx.in_use = NULL;
    {
        an_jdoc *d = an_json_parse(res.buf, res.len, NULL, 0);
        const an_json *t = an_json_get(d ? an_jdoc_root(d) : NULL, "tokens");
        CHECK(t && t->type == AN_J_ARR && t->u.arr.n == 4);
        an_jdoc_free(d);
    }
    CHECK(call(&tb, "infer.generate", "{\"tokens\":[1,2,64],\"n_out\":4}", &res, "allow") == AN_CALL_FAILED);   /* id outside vocab */
    CHECK(call(&tb, "infer.generate", "{\"tokens\":[],\"n_out\":4}", &res, "allow") == AN_CALL_FAILED);
    CHECK(call(&tb, "infer.generate", "{\"n_out\":4}", &res, "allow") == AN_CALL_FAILED);
    CHECK(call(&tb, "infer.generate", "{\"prompt\":\"x\",\"tokens\":[1],\"n_out\":4}", &res, "allow") == AN_CALL_FAILED);
    CHECK(call(&tb, "infer.generate", "{\"prompt\":\"x\",\"n_out\":4}", &res, "allow") == AN_CALL_FAILED); /* no text here */
    CHECK(call(&tb, "infer.generate", "{\"tokens\":[1],\"n_out\":64}", &res, "allow") == AN_CALL_FAILED);       /* context */
    CHECK(call(&tb, "infer.generate", "{\"tokens\":[1,\"a\"],\"n_out\":4}", &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "infer.generate", "{\"tokens\":3,\"n_out\":4}", &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "caps.list", "{}", &res, "deny") == AN_CALL_DENIED); /* runner has no caps.read */
    tb.ctx.model = NULL;
    CHECK(call(&tb, "infer.generate", "{\"tokens\":[1],\"n_out\":1}", &res, "allow") == AN_CALL_FAILED);        /* no model */
    tb.agent = "assistant";
    tb.ctx.backend = &AN_BACKEND_REF;
    tb.ctx.model = model;

    /* files:  docs/a.txt, docs/private/secret.txt, outside/outside.txt,
     * links:  docs/escape -> outside, docs/alias -> docs/sub, docs/hidden -> docs/private */
    char path[1024];
    CHECK(make_dir("docs") == 0 && make_dir("docs/private") == 0 && make_dir("docs/sub") == 0 && make_dir("outside") == 0);
    CHECK(put("docs/a.txt", "hello\n") == 0 && put("docs/sub/s.txt", "hello\n") == 0);
    CHECK(put("docs/private/secret.txt", "secret") == 0 && put("outside/outside.txt", "outside") == 0);
    CHECK(write_file(in_root("docs/bin.dat"), "a\0b", 3) == 0);
    CHECK(put("docs/latin1.txt", "caf\xE9") == 0 && put("docs/utf8.txt", "\xC3\xA9\xC3\xA9") == 0);
    CHECK(link_dir("docs/escape", "outside") == 0 && link_dir("docs/alias", "docs/sub") == 0);
    CHECK(link_dir("docs/hidden", "docs/private") == 0);

#define READ(rel, extra) (snprintf(json, sizeof(json), "{\"path\":\"%s/%s\"%s}", root, rel, extra), json)
    CHECK(call(&tb, "fs.read_text", READ("docs/a.txt", ""), &res, "allow") == AN_CALL_OK);
    {
        an_jdoc *d = an_json_parse(res.buf, res.len, NULL, 0);
        const an_json *r = d ? an_jdoc_root(d) : NULL;
        CHECK(strcmp(an_json_str(an_json_get(r, "text"), ""), "hello\n") == 0);
        CHECK(an_json_num(an_json_get(r, "bytes"), -1) == 6 && an_json_bool(an_json_get(r, "truncated"), 1) == 0);
        an_jdoc_free(d);
    }
    CHECK(call(&tb, "fs.read_text", READ("docs/a.txt", ",\"max_bytes\":2"), &res, "allow") == AN_CALL_OK);
    CHECK(strstr(res.buf, "\"text\":\"he\"") && strstr(res.buf, "\"truncated\":true"));
    CHECK(call(&tb, "fs.read_text", READ("docs/./private/../a.txt", ""), &res, "allow") == AN_CALL_OK);
    CHECK(call(&tb, "fs.read_text", READ("docs/alias/s.txt", ""), &res, "allow") == AN_CALL_OK); /* link that stays inside */
    CHECK(strstr(res.buf, "hello"));
    /* a multi-byte character cut by the limit is dropped, not emitted broken */
    CHECK(call(&tb, "fs.read_text", READ("docs/utf8.txt", ",\"max_bytes\":3"), &res, "allow") == AN_CALL_OK);
    CHECK(strstr(res.buf, "\"bytes\":2") && strstr(res.buf, "\"text\":\"\xC3\xA9\""));

    CHECK(call(&tb, "fs.read_text", READ("docs/private/secret.txt", ""), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("outside/outside.txt", ""), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("docs/../outside/outside.txt", ""), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("docs/escape/outside.txt", ""), &res, "deny") == AN_CALL_DENIED); /* link out of the grant */
    CHECK(call(&tb, "fs.read_text", READ("docs/hidden/secret.txt", ""), &res, "deny") == AN_CALL_DENIED); /* link into a denied folder */
    CHECK(res.len == 0);
    CHECK(strstr(res.buf ? res.buf : "", "secret") == NULL && strstr(res.buf ? res.buf : "", "outside") == NULL);

    CHECK(call(&tb, "fs.read_text", "{\"path\":\"docs/a.txt\"}", &res, "bad_args") == AN_CALL_BAD_ARGS); /* relative */
    CHECK(call(&tb, "fs.read_text", "{}", &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "fs.read_text", READ("docs/a.txt", ",\"max_bytes\":0"), &res, "allow") == AN_CALL_FAILED);
    CHECK(call(&tb, "fs.read_text", READ("docs/missing.txt", ""), &res, "allow") == AN_CALL_FAILED);
    CHECK(call(&tb, "fs.read_text", READ("docs", ""), &res, "allow") == AN_CALL_FAILED);            /* a directory */
    CHECK(call(&tb, "fs.read_text", READ("docs/bin.dat", ""), &res, "allow") == AN_CALL_FAILED);    /* NUL byte */
    CHECK(call(&tb, "fs.read_text", READ("docs/latin1.txt", ""), &res, "allow") == AN_CALL_FAILED); /* not UTF-8 */
#if defined(_WIN32)
    /* other spellings of the same file, and of the denied folder */
    CHECK(call(&tb, "fs.read_text", READ("DOCS/A.TXT", ""), &res, "allow") == AN_CALL_OK && strstr(res.buf, "/docs/a.txt\""));
    CHECK(call(&tb, "fs.read_text", READ("docs\\\\sub\\\\s.txt", ""), &res, "allow") == AN_CALL_OK);
    CHECK(call(&tb, "fs.read_text", READ("docs/PRIVATE/secret.txt", ""), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("docs/HIDDEN/secret.txt", ""), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("docs/private./secret.txt", ""), &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "fs.read_text", READ("docs/a.txt::$DATA", ""), &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(call(&tb, "fs.read_text", READ("docs/nul", ""), &res, "bad_args") == AN_CALL_BAD_ARGS);
    CHECK(GetShortPathNameA(in_root("docs/private/secret.txt"), path, sizeof(path)) > 0);
    if (strstr(path, "~")) { /* short names are a per-volume setting */
        for (char *c = path; *c; c++) if (*c == '\\') *c = '/';
        snprintf(json, sizeof(json), "{\"path\":\"%s\"}", path);
        CHECK(call(&tb, "fs.read_text", json, &res, "deny") == AN_CALL_DENIED);
    }
    HANDLE lock = CreateFileA(in_root("docs/a.txt"), GENERIC_READ, 0, NULL, OPEN_EXISTING, 0, NULL);
    CHECK(lock != INVALID_HANDLE_VALUE);
    CHECK(call(&tb, "fs.read_text", READ("docs/a.txt", ""), &res, "allow") == AN_CALL_FAILED); /* in use elsewhere */
    CloseHandle(lock);
#else
    /* links to files, a link to nothing, and a pipe nobody writes to */
    CHECK(symlink("a.txt", in_root("docs/flink")) == 0 && symlink("../outside/outside.txt", in_root("docs/fescape")) == 0);
    CHECK(symlink("nowhere", in_root("docs/dangling")) == 0 && mkfifo(in_root("docs/pipe"), 0600) == 0);
    CHECK(call(&tb, "fs.read_text", READ("docs/flink", ""), &res, "allow") == AN_CALL_OK);
    CHECK(call(&tb, "fs.read_text", READ("docs/fescape", ""), &res, "deny") == AN_CALL_DENIED);
    CHECK(call(&tb, "fs.read_text", READ("docs/dangling", ""), &res, "allow") == AN_CALL_FAILED);
    CHECK(call(&tb, "fs.read_text", READ("docs/pipe", ""), &res, "allow") == AN_CALL_FAILED); /* and does not hang */
    /* Another name, and no such file, where the disk tells capitals apart. Where it
     * does not, as on a Mac, it is the denied folder itself. So ask the disk. */
    if (access(in_root("docs/PRIVATE/secret.txt"), F_OK) == 0)
        CHECK(call(&tb, "fs.read_text", READ("docs/PRIVATE/secret.txt", ""), &res, "deny") == AN_CALL_DENIED);
    else CHECK(call(&tb, "fs.read_text", READ("docs/PRIVATE/secret.txt", ""), &res, "allow") == AN_CALL_FAILED);
    (void)path;
#endif
#undef READ

    /* ---- the same toolbox through JSON-RPC ---- */
    an_rpc r;
    r.tb = &tb;
    an_sb out;
    an_sb_init(&out);
    an_jdoc *d;

    CHECK(rpc_error_code(&r, "{", &out) == -32700);
    CHECK(rpc_error_code(&r, "not json", &out) == -32700);
    CHECK(rpc_error_code(&r, "[]", &out) == -32600);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"1.0\",\"method\":\"ping\",\"id\":1}", &out) == -32600);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"2.0\",\"id\":1}", &out) == -32600);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":{}}", &out) == -32600);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"nope\",\"id\":1}", &out) == -32601);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":[1],\"id\":1}", &out) == -32602);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{},\"id\":1}", &out) == -32602);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"nope\"},\"id\":1}", &out) == -32602);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"plan.place\",\"arguments\":{}},\"id\":1}", &out) == -32602);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"fs.read_text\",\"arguments\":{\"path\":\"" ROOT "/etc/hostname\"}},\"id\":1}", &out) == -32001);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"infer.generate\",\"arguments\":{\"tokens\":[1],\"n_out\":1}},\"id\":1}", &out) == -32002);
    CHECK(rpc_error_code(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"plan.place\",\"arguments\":{\"model\":\"nope\",\"n_prompt\":1,\"n_out\":1}},\"id\":1}", &out) == -32000);

    d = rpc(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"id\":\"abc\"}", &out);
    CHECK(d != NULL);
    if (d) {
        const an_json *root_obj = an_jdoc_root(d);
        CHECK(strcmp(an_json_str(an_json_get(root_obj, "id"), ""), "abc") == 0); /* id echoed with its type */
        CHECK(strcmp(an_json_str(an_json_get(an_json_get(root_obj, "result"), "agent"), ""), "assistant") == 0);
        an_jdoc_free(d);
    }
    d = rpc(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":7}", &out);
    CHECK(d != NULL);
    if (d) {
        const an_json *tools = an_json_get(an_json_get(an_jdoc_root(d), "result"), "tools");
        CHECK(an_json_num(an_json_get(an_jdoc_root(d), "id"), 0) == 7);
        CHECK(tools && tools->type == AN_J_ARR && tools->u.arr.n == 4);
        for (size_t i = 0; tools && i < tools->u.arr.n; i++) {
            const an_json *t = tools->u.arr.items[i];
            CHECK(an_json_str(an_json_get(t, "name"), NULL) && an_json_str(an_json_get(t, "capability"), NULL));
            CHECK(an_json_get(an_json_get(t, "inputSchema"), "properties") != NULL);
        }
        if (tools && tools->u.arr.n == 4) {
            CHECK(strcmp(an_json_str(an_json_get(tools->u.arr.items[0], "access"), ""), "allow") == 0);   /* caps.list */
            CHECK(strcmp(an_json_str(an_json_get(tools->u.arr.items[2], "access"), ""), "by path") == 0); /* fs.read_text */
            CHECK(strcmp(an_json_str(an_json_get(tools->u.arr.items[3], "access"), ""), "ask") == 0);     /* infer.generate */
        }
        an_jdoc_free(d);
    }
    d = rpc(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"caps.list\"},\"id\":2}", &out);
    CHECK(d != NULL);
    if (d) {
        const an_json *content = an_json_get(an_json_get(an_jdoc_root(d), "result"), "content");
        CHECK(strcmp(an_json_str(an_json_get(content, "name"), ""), "laptop-unified") == 0);
        an_jdoc_free(d);
    }
    /* a notification runs but is never answered, even when it fails */
    int before = g_audit_lines;
    CHECK(rpc(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"caps.list\"}}", &out) == NULL);
    CHECK(g_audit_lines == before + 1);
    CHECK(rpc(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"nope\"}", &out) == NULL);
    /* an id comes back exactly as it was sent, whatever a double makes of it */
    static const char *const IDS[] = {"9007199254740993", "12345678901234567890", "-9223372036854775808", "1.10", "1e2", "0", "-5"};
    for (size_t i = 0; i < sizeof(IDS) / sizeof(IDS[0]); i++) {
        char want[80];
        snprintf(json, sizeof(json), "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":%s}", IDS[i]);
        snprintf(want, sizeof(want), "\"id\":%s,", IDS[i]);
        d = rpc(&r, json, &out);
        CHECK(d && strstr(out.buf, want));
        an_jdoc_free(d);
    }
    /* "id": null is answered, with a null id */
    d = rpc(&r, "{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":null}", &out);
    CHECK(d && an_json_get(an_jdoc_root(d), "id") && an_json_get(an_jdoc_root(d), "id")->type == AN_J_NULL);
    an_jdoc_free(d);

    an_sb_free(&out);
    an_sb_free(&res);
    an_ref_model_free(model);
}

/* A file is written beside the old one, and only a whole one takes its place. */
static void test_write_whole(void)
{
    char path[1024], part[1100], buf[16], err[200];
    size_t len = 0;
    int more = 0;
    snprintf(path, sizeof(path), "%s", in_root("costs.json"));
    snprintf(part, sizeof(part), "%s.part", path);
    CHECK(an_write_whole(path, "old\n", 4) == 0);
    CHECK(an_write_whole(path, "newer\n", 6) == 0); /* over one that is there */
    CHECK(an_fs_read(path, NULL, buf, sizeof(buf), &len, &more, err, sizeof(err)) == 0 && len == 6 && memcmp(buf, "newer\n", 6) == 0);
    FILE *f = an_fopen(part, "rb"); /* and nothing is left beside it */
    CHECK(f == NULL);
    if (f) fclose(f);
    CHECK(make_dir("costs.json.part") == 0); /* the place beside it cannot be written */
    CHECK(an_write_whole(path, "lost\n", 5) == -1);
    len = 0;
    CHECK(an_fs_read(path, NULL, buf, sizeof(buf), &len, &more, err, sizeof(err)) == 0 && len == 6 && memcmp(buf, "newer\n", 6) == 0);
    CHECK(an_remove(path) == 0);
}

/* A name is free only when the system says that no file has it. Opening a
 * file to see whether it is there takes for free what cannot be opened. */
static void test_name_free(void)
{
    char path[1024], other[1100];
    FILE *f;
    snprintf(path, sizeof(path), "%s", in_root("there.txt"));
    CHECK(an_name_free(path) == 1);
    CHECK(an_write_whole(path, "x\n", 2) == 0);
    CHECK(an_name_free(path) == 0);
    snprintf(other, sizeof(other), "%s/under", path); /* what it would be in is a file */
    CHECK(an_name_free(other) == 1);
    snprintf(other, sizeof(other), "%s", in_root("no-folder/x")); /* and here it is not there */
    CHECK(an_name_free(other) == 1);
    CHECK(make_dir("a-folder") == 0);
    snprintf(other, sizeof(other), "%s", in_root("a-folder"));
    CHECK(an_name_free(other) == 0);
#if defined(_WIN32)
    /* a file that another program holds for itself cannot be opened, and is there */
    HANDLE held = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    CHECK(held != INVALID_HANDLE_VALUE);
    f = an_fopen(path, "rb");
    CHECK(f == NULL);
    if (f) fclose(f);
    CHECK(an_name_free(path) == 0);
    if (held != INVALID_HANDLE_VALUE) CloseHandle(held);
    CHECK(an_name_free("D:/a\xff" "b") == -1); /* no name in UTF-8: the system is not even asked */
#else
    /* a file that may not be read, and one that may only be written */
    CHECK(chmod(path, 0) == 0);
    f = an_fopen(path, "rb");
    if (geteuid() != 0) { /* root opens anything */
        CHECK(f == NULL);
    }
    if (f) fclose(f);
    CHECK(an_name_free(path) == 0);
    CHECK(chmod(path, 0200) == 0);
    CHECK(an_name_free(path) == 0);
    CHECK(chmod(path, 0600) == 0);
    /* a link is looked at itself: one that leads nowhere is there */
    snprintf(other, sizeof(other), "%s", in_root("leads-nowhere"));
    CHECK(symlink("/no/such/file/anywhere", other) == 0);
    f = an_fopen(other, "rb");
    CHECK(f == NULL);
    if (f) fclose(f);
    CHECK(an_name_free(other) == 0);
    CHECK(unlink(other) == 0);
    /* in a folder that may not be looked into, the system does not say */
    CHECK(make_dir("closed") == 0);
    CHECK(chmod(in_root("closed"), 0) == 0);
    snprintf(other, sizeof(other), "%s", in_root("closed/x"));
    if (geteuid() != 0) {
        CHECK(an_name_free(other) == -1);
    }
    CHECK(chmod(in_root("closed"), 0700) == 0);
#endif
    CHECK(an_remove(path) == 0);
    CHECK(an_name_free(path) == 1);
}

/* The place for a file that is to be written: both of its names free, and a
 * file can be made there. What is in the way stays as it was. */
static void test_place_free(void)
{
    char path[1024], part[1100], other[1100], err[1400] = "", buf[32];
    size_t len = 0;
    int more = 0;
    snprintf(path, sizeof(path), "%s", in_root("out.gguf"));
    snprintf(part, sizeof(part), "%s.part", path);
    CHECK(an_place_free(path, 0, err, sizeof(err)) == 0);
    CHECK(an_name_free(path) == 1 && an_name_free(part) == 1); /* nothing is left of the look */
    /* held: the file beside it stays, and the same name does not pass twice */
    CHECK(an_place_free(path, 1, err, sizeof(err)) == 0);
    CHECK(an_name_free(path) == 1 && an_name_free(part) == 0);
    err[0] = '\0';
    CHECK(an_place_free(path, 0, err, sizeof(err)) == -1 && strstr(err, "out.gguf.part exists already"));
    CHECK(an_name_free(part) == 0); /* which the second look does not remove */
    CHECK(an_remove(part) == 0);
    /* a file of someone's beside it, under the name a file is first written under */
    CHECK(put("out.gguf.part", "mine") == 0);
    err[0] = '\0';
    CHECK(an_place_free(path, 0, err, sizeof(err)) == -1 && strstr(err, "out.gguf.part exists already"));
    CHECK(an_fs_read(part, NULL, buf, sizeof(buf), &len, &more, err, sizeof(err)) == 0 && len == 4 && memcmp(buf, "mine", 4) == 0);
    CHECK(an_remove(part) == 0);
    /* a file of the name itself */
    CHECK(put("out.gguf", "mine") == 0);
    err[0] = '\0';
    CHECK(an_place_free(path, 1, err, sizeof(err)) == -1 && strstr(err, "out.gguf exists already"));
    CHECK(an_name_free(part) == 1);
    /* a folder of the name, and a folder that is not there */
    CHECK(make_dir("out-folder") == 0);
    snprintf(other, sizeof(other), "%s", in_root("out-folder"));
    err[0] = '\0';
    CHECK(an_place_free(other, 0, err, sizeof(err)) == -1 && strstr(err, "out-folder exists already"));
    snprintf(other, sizeof(other), "%s", in_root("no-folder/out.gguf"));
    err[0] = '\0';
    CHECK(an_place_free(other, 0, err, sizeof(err)) == -1 && strstr(err, "cannot write ") && strstr(err, "no-folder/out.gguf: the folder it goes in has to be there"));
#if defined(_WIN32)
    /* a file that another program holds for itself cannot be opened, and is there */
    HANDLE held = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, 0, NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    CHECK(held != INVALID_HANDLE_VALUE);
    err[0] = '\0';
    CHECK(an_place_free(path, 0, err, sizeof(err)) == -1 && strstr(err, "out.gguf exists already"));
    if (held != INVALID_HANDLE_VALUE) CloseHandle(held);
    CHECK(an_remove(path) == 0);
    /* where the system does not say whether a file is there, nothing is written */
    err[0] = '\0';
    CHECK(an_place_free("D:/a\xff" "b", 0, err, sizeof(err)) == -1 && strstr(err, "it cannot be seen whether a file of this name is there"));
#else
    struct stat st;
    CHECK(make_dir("shut") == 0 && chmod(in_root("shut"), 0) == 0);
    snprintf(other, sizeof(other), "%s", in_root("shut/out.gguf"));
    err[0] = '\0';
    if (geteuid() != 0) { /* root looks into any folder */
        CHECK(an_place_free(other, 0, err, sizeof(err)) == -1 && strstr(err, "it cannot be seen whether a file of this name is there"));
    }
    CHECK(chmod(in_root("shut"), 0700) == 0);
    /* a file that may not be read is there */
    CHECK(chmod(path, 0) == 0);
    err[0] = '\0';
    CHECK(an_place_free(path, 0, err, sizeof(err)) == -1 && strstr(err, "out.gguf exists already"));
    CHECK(an_name_free(part) == 1);
    CHECK(an_remove(path) == 0);
    /* a file beside it that may only be written is there, and still there afterwards */
    CHECK(put("out.gguf.part", "mine") == 0 && chmod(part, 0200) == 0);
    err[0] = '\0';
    CHECK(an_place_free(path, 0, err, sizeof(err)) == -1 && strstr(err, "out.gguf.part exists already"));
    CHECK(chmod(part, 0600) == 0);
    len = 0;
    CHECK(an_fs_read(part, NULL, buf, sizeof(buf), &len, &more, err, sizeof(err)) == 0 && len == 4 && memcmp(buf, "mine", 4) == 0);
    CHECK(an_remove(part) == 0);
    /* a link that leads nowhere is there too, under either name: nothing is written through it */
    for (int i = 0; i < 2; i++) {
        const char *name = i ? part : path;
        CHECK(symlink(in_root("where-the-link-leads"), name) == 0);
        err[0] = '\0';
        CHECK(an_place_free(path, 0, err, sizeof(err)) == -1 && strstr(err, i ? "out.gguf.part exists already" : "out.gguf exists already"));
        CHECK(lstat(name, &st) == 0 && S_ISLNK(st.st_mode));
        CHECK(an_name_free(in_root("where-the-link-leads")) == 1);
        CHECK(unlink(name) == 0);
    }
#endif
    CHECK(an_name_free(path) == 1 && an_name_free(part) == 1);
}

int main(void)
{
    test_paths();
    test_policy();
    test_policy_against_tools();
    if (make_root() == 0) {
        test_write_whole();
        test_name_free();
        test_place_free();
        test_toolbox_and_rpc();
        test_linked_scopes();
#if !defined(_WIN32)
        test_other_names();
#endif
        remove_root();
    } else FAIL("no temporary folder");
    return t_report("tools");
}
