/* Work in the background that gives way. The background copy is this program
 * again; what it then does is said in the environment. */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#endif
#include "../src/files.h"
#include "../src/giveway.h"
#include "../src/threads.h"
#include "mediatoros/caps.h"
#include "t.h"

#include <stdlib.h>
#if !defined(_WIN32)
#include <pwd.h>
#include <signal.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

static char g_ticks[64], g_stop[64], g_name[64];

static void die_at_once(void)
{
#if defined(_WIN32)
    TerminateProcess(GetCurrentProcess(), 3); /* what abort() comes to, without its message */
#else
    kill(getpid(), SIGKILL);
#endif
}

static void set_role(const char *role)
{
#if defined(_WIN32)
    SetEnvironmentVariableA("GIVEWAY_ROLE", role);
#else
    setenv("GIVEWAY_ROLE", role, 1);
#endif
}

static int number(void)
{
#if defined(_WIN32)
    return (int)GetCurrentProcessId();
#else
    return (int)getpid();
#endif
}

static long size_of(const char *path)
{
    FILE *f = an_fopen(path, "rb");
    if (!f) return 0;
    fseek(f, 0, SEEK_END);
    long n = ftell(f);
    fclose(f);
    return n;
}

static void touch(const char *path)
{
    FILE *f = an_fopen(path, "ab");
    if (f) fputc('.', f), fclose(f);
}

static void tick(void *unused)
{
    (void)unused;
    while (size_of(g_stop) == 0) {
        touch(g_ticks);
        an_sleep_s(0.005);
    }
}

/* ---------- in the background copy ---------------------------------------- */

static int as_child(void)
{
    char role[32] = "";
#if defined(_WIN32)
    GetEnvironmentVariableA("GIVEWAY_ROLE", role, sizeof(role));
    int low = GetPriorityClass(GetCurrentProcess()) == BELOW_NORMAL_PRIORITY_CLASS;
#else
    const char *given = getenv("GIVEWAY_ROLE");
    snprintf(role, sizeof(role), "%s", given ? given : "");
    int low = getpriority(PRIO_PROCESS, 0) >= 10;
#endif
    if (strcmp(role, "low") == 0) return low ? 0 : 1;
    if (strcmp(role, "two") == 0) return 2;
    if (strcmp(role, "many") == 0) return 77;
#if !defined(_WIN32)
    if (strcmp(role, "print") == 0) return write(1, "x", 1) == 1 ? 1 : 0; /* to nobody: see main */
#endif
    if (strcmp(role, "crash") == 0) {
        an_busy_begin(an_busy_open(g_name)); /* and never says that it is over */
        die_at_once();
    }
    if (strcmp(role, "tick") == 0) { /* on several threads: all of them have to stop */
        an_thread t[3];
        for (int i = 0; i < 3; i++) an_thread_start(&t[i], tick, NULL);
        for (int i = 0; i < 3; i++) an_thread_join(&t[i]);
        return 0;
    }
    return 99;
}

/* ---------- here ----------------------------------------------------------- */

static double g_paused_at, g_resumed_at;
static int g_pauses, g_resumes;
static void on_pause(int paused)
{
    if (paused) g_paused_at = an_now_s(), g_pauses++;
    else g_resumed_at = an_now_s(), g_resumes++;
}

typedef struct {
    char **argv;
    an_busy *busy;
    int rc, code, over;
} job;

static void run_job(void *arg)
{
    job *j = (job *)arg;
    char err[200] = "";
    j->rc = an_background_run(j->argv, j->busy, on_pause, &j->code, err, sizeof(err));
    if (err[0]) fprintf(stderr, "%s\n", err);
    j->over = 1;
}

static int run_as(char **argv, const char *role)
{
    job j = {argv, NULL, -1, -5, 0};
    set_role(role);
    run_job(&j);
    return j.rc == 0 ? j.code : -100;
}

/* Waits up to 20 s, as the machine may be busy. */
static int grows(const char *path)
{
    long n = size_of(path);
    for (int i = 0; i < 1000; i++) {
        if (size_of(path) > n + 3) return 1;
        an_sleep_s(0.02);
    }
    return 0;
}

/* The size once it has stopped changing. A copy told to stop still finishes
 * what it was writing, and on a busy machine it may have to wait for its turn
 * to do so. -1 if it goes on for 20 s. */
static long settled(const char *path)
{
    long n = size_of(path);
    for (int i = 0, same = 0; i < 1000; i++) {
        an_sleep_s(0.02);
        long now = size_of(path);
        same = now == n ? same + 1 : 0;
        if (same == 15) return n;
        n = now;
    }
    return -1;
}

/* A program that starts a background copy and is then killed. */
static int as_starter(char **argv)
{
    job j = {argv, NULL, -1, -5, 0};
    an_thread t;
    set_role("tick");
    if (an_thread_start(&t, run_job, &j) == 0) grows(g_ticks);
    die_at_once();
    return 0;
}

static int wait_for(const int *count, int n)
{
    for (int i = 0; i < 1000 && *(volatile const int *)count < n; i++) an_sleep_s(0.02);
    return *count >= n;
}

int main(int argc, char **argv)
{
    const char *given = getenv("GIVEWAY_ID");
    char id[32];
    snprintf(id, sizeof(id), "%d", given ? atoi(given) : number());
    snprintf(g_ticks, sizeof(g_ticks), "giveway-%s.ticks", id);
    snprintf(g_stop, sizeof(g_stop), "giveway-%s.stop", id);
    snprintf(g_name, sizeof(g_name), "mediatoros-test-%s", id);
    if (an_background_child()) return as_child();
    if (argc == 2 && strcmp(argv[1], "start-and-die") == 0) return as_starter(argv);
#if defined(_WIN32)
    SetEnvironmentVariableA("GIVEWAY_ID", id);
#else
    setenv("GIVEWAY_ID", id, 1);
#endif

    /* saying that someone is waiting */
    an_busy *a = an_busy_open(g_name), *b = an_busy_open(g_name), *look = an_busy_open(g_name);
    CHECK(a && b && look);
    CHECK(!an_busy_anyone(look));
    an_busy_begin(a);
    CHECK(an_busy_anyone(look));
    an_busy_begin(b);
    an_busy_end(a);
    CHECK(an_busy_anyone(look)); /* the other one still is */
    an_busy_end(b);
    CHECK(!an_busy_anyone(look));
    an_busy_end(b);
    an_busy_begin(a);
    an_busy_close(a);
    CHECK(!an_busy_anyone(look));
    a = an_busy_open(g_name);
    an_busy_begin(NULL);
    an_busy_end(NULL);
    an_busy_close(NULL);
    CHECK(!an_busy_anyone(NULL));
#if !defined(_WIN32)
    { /* the name in /tmp is taken by something that is no file of ours, as when another
       * user made it first: the mark is kept in the home folder, and still works */
        char taken[200], home[1200], name[96];
        const struct passwd *pw = getpwuid(getuid());
        snprintf(name, sizeof(name), "%.60s-taken", g_name);
        snprintf(taken, sizeof(taken), "/tmp/%s-%lu", name, (unsigned long)getuid());
        if (pw && access(pw->pw_dir, W_OK) == 0) { /* a build user without a home folder has /tmp alone */
            CHECK(mkdir(taken, 0700) == 0);
            an_busy *x = an_busy_open(name), *y = an_busy_open(name);
            CHECK(x && y);
            CHECK(!an_busy_anyone(y));
            an_busy_begin(x);
            CHECK(an_busy_anyone(y));
            an_busy_end(x);
            CHECK(!an_busy_anyone(y));
            /* the name in /tmp is given back: a session that starts now takes it, and
             * still meets the ones from before, at home */
            CHECK(rmdir(taken) == 0);
            an_busy *z = an_busy_open(name);
            CHECK(z != NULL);
            an_busy_begin(x);
            CHECK(an_busy_anyone(z) && an_busy_anyone(y));
            an_busy_end(x);
            CHECK(!an_busy_anyone(z));
            an_busy_begin(z);
            CHECK(an_busy_anyone(y));
            an_busy_end(z);
            CHECK(!an_busy_anyone(y));
            an_busy_close(x);
            an_busy_close(y);
            an_busy_close(z);
            snprintf(home, sizeof(home), "%s/.%s", pw ? pw->pw_dir : "", name);
            CHECK(remove(home) == 0 && remove(taken) == 0);
        }
    }
#endif

    /* how the copy ended is passed on */
    CHECK(!an_background_child());
#if !defined(_WIN32)
    { /* what it prints goes to a program that has ended */
        int p[2], out = dup(1);
        CHECK(out >= 0 && pipe(p) == 0 && close(p[0]) == 0 && dup2(p[1], 1) == 1);
        int code = run_as(argv, "print");
        CHECK(dup2(out, 1) == 1 && close(out) == 0 && close(p[1]) == 0);
        CHECK(code == 0);
    }
#endif
    CHECK(run_as(argv, "low") == 0);
#if !defined(_WIN32)
    { /* and started from a raised priority, where this program may raise its own and come back (root
       * may): the copy has to end at the lowest all the same, and not 19 below where it started */
        int was = getpriority(PRIO_PROCESS, 0);
        if (was > -15 && setpriority(PRIO_PROCESS, 0, -15) == 0) {
            CHECK(run_as(argv, "low") == 0);
            CHECK(setpriority(PRIO_PROCESS, 0, was) == 0);
        }
    }
#endif
    CHECK(run_as(argv, "two") == 2);
    CHECK(run_as(argv, "many") == -1);
    CHECK(run_as(argv, "crash") == -1);
    CHECK(!an_busy_anyone(look)); /* a crash ends the waiting too */
    CHECK(!an_background_child());

    /* it runs, stops for as long as anyone is waiting, and goes on */
    job j = {argv, look, -1, -5, 0};
    an_thread t;
    set_role("tick");
    g_pauses = g_resumes = 0;
    CHECK(an_thread_start(&t, run_job, &j) == 0);
    CHECK(grows(g_ticks));
    CHECK(g_pauses == 0);
    an_busy_begin(a);
    CHECK(wait_for(&g_pauses, 1));
    long still = settled(g_ticks);
    an_sleep_s(0.4);
    CHECK(still >= 0 && size_of(g_ticks) == still);
    an_busy_begin(b);
    an_busy_end(a);
    an_sleep_s(1.5);
    CHECK(size_of(g_ticks) == still && g_resumes == 0);
    double ended = an_now_s();
    an_busy_end(b);
    CHECK(wait_for(&g_resumes, 1));
    CHECK(g_resumed_at - ended >= 0.9); /* not between two questions of one chat */
    CHECK(grows(g_ticks));
    an_busy_begin(a); /* and a second time */
    CHECK(wait_for(&g_pauses, 2));
    still = settled(g_ticks);
    an_sleep_s(0.3);
    CHECK(still >= 0 && size_of(g_ticks) == still && !j.over);
    an_busy_end(a);
    CHECK(wait_for(&g_resumes, 2) && grows(g_ticks));
    touch(g_stop);
    an_thread_join(&t);
    CHECK(j.rc == 0 && j.code == 0 && j.over);
    an_remove(g_stop);

#if defined(_WIN32) || defined(__linux__) /* elsewhere the copy lives on */
    /* it does not outlive the program that started it, even if that is killed */
    char line[1100];
    an_remove(g_ticks);
    snprintf(line, sizeof(line), "\"%s\" start-and-die", argv[0]);
    CHECK(system(line) != 0);
    CHECK(size_of(g_ticks) > 0);
    an_sleep_s(0.3);
    still = size_of(g_ticks);
    an_sleep_s(0.4);
    CHECK(size_of(g_ticks) == still);
    touch(g_stop); /* or a copy that did would never end */
    an_sleep_s(0.1);
#endif

    an_busy_close(a);
    an_busy_close(b);
    an_busy_close(look);
    an_remove(g_ticks);
    an_remove(g_stop);
#if !defined(_WIN32)
    snprintf(id, sizeof(id), "%lu", (unsigned long)getuid());
    snprintf(g_ticks, sizeof(g_ticks), "/tmp/%.40s-%.10s", g_name, id);
    CHECK(remove(g_ticks) == 0);
#endif
    return t_report("giveway");
}
