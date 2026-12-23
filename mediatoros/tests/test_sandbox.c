/* What the operating system stops after an_sandbox_enter. There is no way
 * back out of it, so a second process goes in and this one cleans up. */
#if defined(__linux__)
#define _GNU_SOURCE
#elif !defined(_WIN32)
#define _DARWIN_C_SOURCE 1
#endif
#include "../src/files.h"
#include "../src/giveway.h"
#include "../src/sandbox.h"
#include "../src/threads.h"
#include "mediatoros/json.h"
#include "t.h"

#include <errno.h>
#include <stdlib.h>
#if defined(_WIN32)
#include <direct.h>
#else
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>
#endif
#if defined(__linux__)
#include <fcntl.h>
#include <sys/syscall.h>
#include <sys/xattr.h>
#endif

static char g_dir[300], g_open[340], g_file[380], g_secret[340], g_log[340], g_new[380], g_seen[380];

static void names(const char *dir)
{
    snprintf(g_dir, sizeof(g_dir), "%s", dir);
    snprintf(g_open, sizeof(g_open), "%s/open", dir);
    snprintf(g_file, sizeof(g_file), "%s/open/file.txt", dir);
    snprintf(g_new, sizeof(g_new), "%s/open/new.txt", dir);
    snprintf(g_seen, sizeof(g_seen), "%s/open/seen.txt", dir);
    snprintf(g_secret, sizeof(g_secret), "%s/secret.txt", dir);
    snprintf(g_log, sizeof(g_log), "%s/log.txt", dir);
}

static void put(const char *path, const char *text)
{
    FILE *f = an_fopen(path, "wb");
    CHECK(f && fputs(text, f) >= 0);
    if (f) fclose(f);
}

static int can_read(const char *path)
{
    char buf[100], err[200];
    size_t len;
    int more;
    return an_fs_read(path, NULL, buf, sizeof(buf), &len, &more, err, sizeof(err)) == 0 && len > 0;
}

static int can_write(const char *path, const char *mode)
{
    FILE *f = an_fopen(path, mode);
    int ok = f && fputs("x", f) >= 0;
    if (f && fclose(f) != 0) ok = 0;
    return ok;
}

static int can_start_program(void)
{
#if defined(_WIN32)
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    wchar_t cmd[] = L"cmd.exe /c exit 7";
    DWORD code = 0;
    memset(&si, 0, sizeof(si));
    si.cb = sizeof(si);
    if (!CreateProcessW(NULL, cmd, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, NULL, &si, &pi)) return 0;
    WaitForSingleObject(pi.hProcess, 10000);
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hProcess);
    CloseHandle(pi.hThread);
    return code == 7;
#else
    int st = 0;
    pid_t p = fork();
    if (p == 0) {
        execl("/bin/sh", "sh", "-c", "exit 7", (char *)NULL);
        _exit(1);
    }
    return p > 0 && waitpid(p, &st, 0) == p && WIFEXITED(st) && WEXITSTATUS(st) == 7;
#endif
}

/* a thread that was there first is held as well */
static volatile int g_go, g_early_secret = -1, g_early_file = -1;
static void early(void *arg)
{
    (void)arg;
    while (!g_go) an_sleep_s(0.01);
    g_early_secret = can_read(g_secret);
    g_early_file = can_read(g_file);
}

/* What another program sees: writes that somebody says a model is in use. */
#define BUSY_NAME "mediatoros-test-sandbox"
static volatile int g_over, g_was_seen;
static void watch(void *arg)
{
    while (!g_over) {
        if (!g_was_seen && an_busy_anyone((an_busy *)arg)) put(g_seen, "yes"), g_was_seen = 1;
        an_sleep_s(0.005);
    }
}

/* mode 0: only some paths; 1: reading is not limited; 2: as 0, with another thread there already */
static int inside(int mode)
{
    int no_limit = mode == 1, threads = mode == 2;
    an_sandbox_state s;
    an_thread t;
    char missing[400];
    snprintf(missing, sizeof(missing), "%s/nothing-here", g_dir);
    const char *paths[2] = {g_open, missing};
    FILE *log = an_fopen(g_log, "ab");
    an_busy *busy = an_busy_open(BUSY_NAME);
    CHECK(busy != NULL && !can_read(g_seen));
    CHECK(can_read(g_file) && can_read(g_secret) && can_start_program() && log);
    if (threads) CHECK(an_thread_start(&t, early, NULL) == 0);
    an_sandbox_enter(paths, no_limit ? -1 : 2, &s);
    printf("sandbox: reads %d, writes %d, programs %d, network %d. %s\n", s.reads, s.writes, s.programs, s.network, s.note);
    g_go = 1;
    if (threads) an_thread_join(&t);

    CHECK(can_read(g_file) && (!threads || g_early_file == 1));
    if (s.reads) CHECK(can_read(g_secret) == no_limit && (!threads || g_early_secret == 0));
#if defined(__linux__)
    /* unless this kernel has no Landlock, only the older thread can be a reason not to have it all */
    if (!strstr(s.note, "no Landlock")) {
        CHECK((s.reads && s.writes) || threads);
        CHECK(can_read(g_secret) == no_limit && !can_write(g_new, "wb"));
        if (threads && !s.reads) CHECK(strstr(s.note, "threads") != NULL);
    }
#endif
    if (s.reads && !no_limit) CHECK(strstr(s.note, "nothing-here") != NULL);
    if (s.writes) CHECK(!can_write(g_file, "ab") && !can_write(g_new, "wb") && !can_write(g_secret, "wb") && remove(g_file) != 0);
    if (s.programs) CHECK(!can_start_program());
#if defined(__linux__)
    if (s.writes) { /* what changes a file without opening it for writing */
        struct stat st;
        CHECK(chmod(g_secret, 0666) != 0 && fchmodat(AT_FDCWD, g_secret, 0666, 0) != 0);
        CHECK(chown(g_secret, geteuid(), getegid()) != 0 && lchown(g_secret, geteuid(), getegid()) != 0);
        CHECK(utimensat(AT_FDCWD, g_secret, NULL, 0) != 0 && setxattr(g_secret, "user.x", "y", 1, 0) != 0 && errno == EPERM);
        /* EPERM is from the filter, which has to hold these without Landlock's help: before version 3 there is none */
        CHECK(truncate(g_secret, 0) != 0 && errno == EPERM);
        CHECK(syscall(SYS_openat, AT_FDCWD, g_file, O_RDONLY | O_TRUNC) < 0 && errno == EPERM);
#if defined(SYS_open)
        CHECK(syscall(SYS_open, g_file, O_RDONLY | O_TRUNC) < 0 && errno == EPERM);
#endif
        CHECK(stat(g_secret, &st) == 0 && st.st_size == 17 && (st.st_mode & 0777) == 0600 && stat(g_file, &st) == 0 && st.st_size == 13);
    }
#endif
    /* training elsewhere still hears that a model is in use here */
    an_busy_begin(busy);
    int heard = 0;
    for (int i = 0; i < 1000 && !heard; i++) an_sleep_s(0.02), heard = can_read(g_seen);
    CHECK(heard);
    an_busy_end(busy);
    an_busy_close(busy);
    CHECK(log && fputs("still open\n", log) >= 0 && fflush(log) == 0); /* the audit log goes on */
    if (log) fclose(log);
#if defined(_WIN32)
    CHECK(s.programs && s.writes && !s.reads && !s.network);
#else
    if (s.network) {
        CHECK(socket(AF_INET, SOCK_STREAM, 0) < 0 && errno == EPERM);
        CHECK(socket(AF_INET, SOCK_DGRAM, 0) < 0 && socket(AF_UNIX, SOCK_STREAM, 0) < 0);
        int two[2];
        CHECK(socketpair(AF_UNIX, SOCK_DGRAM, 0, two) != 0 && errno == EPERM);
        CHECK(connect(0, (const struct sockaddr *)&two, 2) != 0 && errno == EPERM);
    }
#endif
#if defined(__linux__)
    CHECK(s.programs && s.network);
#endif
    return t_failures ? 1 : 0;
}

int main(int argc, char **argv)
{
#if defined(_WIN32)
    if (argc == 4) {
        names(argv[2]);
        return inside(argv[3][0] - '0');
    }
    char dir[MAX_PATH], self[MAX_PATH], cmd[3 * MAX_PATH];
    DWORD n = GetCurrentDirectoryA(MAX_PATH, dir);
    snprintf(dir + n, sizeof(dir) - n, "\\test_sandbox_%lu", (unsigned long)GetCurrentProcessId());
    for (char *c = dir; *c; c++)
        if (*c == '\\') *c = '/';
    CHECK(_mkdir(dir) == 0);
#else
    (void)argc;
    (void)argv;
    char dir[] = "/tmp/mediatoros-test-XXXXXX";
    CHECK(mkdtemp(dir) != NULL);
#endif
    char real[300];
    CHECK(an_fs_resolve(dir, real, sizeof(real)) == 0);
    names(real);
#if defined(_WIN32)
    CHECK(_mkdir(g_open) == 0);
#else
    CHECK(mkdir(g_open, 0700) == 0);
#endif
    put(g_file, "for the agent");
    put(g_secret, "not for the agent");
#if !defined(_WIN32)
    CHECK(chmod(g_secret, 0600) == 0);
#endif
    an_thread watcher;
    an_busy *look = an_busy_open(BUSY_NAME);
    CHECK(an_thread_start(&watcher, watch, look) == 0);
    for (int mode = 0; mode < 3; mode++) {
        g_was_seen = 0;
        fflush(stdout);
#if defined(_WIN32)
        STARTUPINFOA si;
        PROCESS_INFORMATION pi;
        DWORD code = 99;
        memset(&si, 0, sizeof(si));
        si.cb = sizeof(si);
        GetModuleFileNameA(NULL, self, sizeof(self));
        snprintf(cmd, sizeof(cmd), "\"%s\" inside \"%s\" %d", self, g_dir, mode);
        if (CreateProcessA(NULL, cmd, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) {
            WaitForSingleObject(pi.hProcess, 60000);
            GetExitCodeProcess(pi.hProcess, &code);
            CloseHandle(pi.hProcess);
            CloseHandle(pi.hThread);
        }
        CHECK(code == 0);
#else
        int st = -1;
        pid_t p = fork();
        if (p == 0) {
            t_failures = 0;
            int rc = inside(mode);
            fflush(stdout);
            _exit(rc);
        }
        CHECK(p > 0 && waitpid(p, &st, 0) == p && WIFEXITED(st) && WEXITSTATUS(st) == 0);
#endif
        CHECK(g_was_seen);
        g_was_seen = 1; /* also if it failed: nothing is written from here on */
        an_sleep_s(0.02);
        an_remove(g_seen);
    }
    g_over = 1;
    an_thread_join(&watcher);
    CHECK(!an_busy_anyone(look));
    an_busy_close(look);
#if !defined(_WIN32)
    char lock[100];
    snprintf(lock, sizeof(lock), "/tmp/" BUSY_NAME "-%lu", (unsigned long)getuid());
    remove(lock);
#endif
    CHECK(can_read(g_file) && can_read(g_secret));
    remove(g_file);
    remove(g_new);
    remove(g_secret);
    remove(g_log);
#if defined(_WIN32)
    _rmdir(g_open);
    CHECK(_rmdir(g_dir) == 0);
#else
    rmdir(g_open);
    CHECK(rmdir(g_dir) == 0);
#endif
    return t_report("sandbox");
}
