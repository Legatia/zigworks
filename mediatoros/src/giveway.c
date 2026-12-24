#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#endif

#include "giveway.h"

#include "mediatoros/plan.h"
#include "threads.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <tlhelp32.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <pwd.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#if defined(__linux__)
#include <sys/prctl.h>
#elif defined(__APPLE__)
#include <mach-o/dyld.h>
#endif
#endif

#define MARK "MEDIATOROS_BACKGROUND" /* in the environment of the second copy */
#define LOOK_EVERY_S 0.02
#define QUIET_S 1.0 /* how long nobody has to be waiting before the work goes on */

static int bfail(char *err, size_t errlen, const char *msg)
{
    if (err && errlen) an_strlcpy(err, msg, errlen);
    return -1;
}

/* The loop is the same everywhere; these are not. */
typedef struct child child;
static int child_start(child *c, char **argv, char *err, size_t errlen);
static int child_ended(child *c, int *exit_code); /* waits LOOK_EVERY_S at most */
static void child_freeze(child *c);
static void child_thaw(child *c);
static void child_free(child *c);

#if defined(_WIN32)

/* An event that exists as long as somebody holds it. Nothing is left behind,
 * and a program that crashes lets go of it. */
struct an_busy {
    WCHAR name[80];
    HANDLE held;
};

an_busy *an_busy_open(const char *name)
{
    char full[80];
    an_busy *b = (an_busy *)calloc(1, sizeof(*b));
    if (!b) return NULL;
    if (snprintf(full, sizeof(full), "Local\\%s", name) >= (int)sizeof(full) ||
        !MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, full, -1, b->name, 80)) {
        free(b);
        return NULL;
    }
    return b;
}

void an_busy_close(an_busy *b)
{
    if (!b) return;
    an_busy_end(b);
    free(b);
}

void an_busy_begin(an_busy *b)
{
    /* asks for the least there is, which a sandboxed program may have too */
    if (b && !b->held) b->held = CreateEventExW(NULL, b->name, CREATE_EVENT_MANUAL_RESET, SYNCHRONIZE);
}

void an_busy_end(an_busy *b)
{
    if (!b || !b->held) return;
    CloseHandle(b->held);
    b->held = NULL;
}

int an_busy_anyone(an_busy *b)
{
    HANDLE h = b ? OpenEventW(SYNCHRONIZE, FALSE, b->name) : NULL;
    if (!h) return 0;
    CloseHandle(h);
    return 1;
}

int an_background_child(void) { return GetEnvironmentVariableW(L"" MARK, NULL, 0) != 0; }

struct child {
    HANDLE process, job;
    DWORD pid;
    HANDLE *frozen; /* its threads */
    DWORD *ids;
    int n, max;
};

static int child_start(child *c, char **argv, char *err, size_t errlen)
{
    (void)argv; /* the command line itself is copied, so nothing has to be quoted again */
    WCHAR path[1024], *line = _wcsdup(GetCommandLineW());
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION limit;
    DWORD n = GetModuleFileNameW(NULL, path, 1024);
    memset(&si, 0, sizeof(si));
    memset(&limit, 0, sizeof(limit));
    si.cb = sizeof(si);
    limit.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    c->job = CreateJobObjectW(NULL, NULL); /* closed when this program ends, however it ends */
    int ok = line && n > 0 && n < 1024 && c->job &&
             SetInformationJobObject(c->job, JobObjectExtendedLimitInformation, &limit, sizeof(limit)) &&
             SetEnvironmentVariableW(L"" MARK, L"1");
    if (ok) ok = CreateProcessW(path, line, NULL, NULL, TRUE, CREATE_SUSPENDED | BELOW_NORMAL_PRIORITY_CLASS, NULL, NULL, &si, &pi);
    SetEnvironmentVariableW(L"" MARK, NULL);
    free(line);
    if (!ok) return bfail(err, errlen, "could not start the background copy of this program");
    c->process = pi.hProcess;
    c->pid = pi.dwProcessId;
    ok = AssignProcessToJobObject(c->job, pi.hProcess) != 0;
    if (ok) ResumeThread(pi.hThread);
    else TerminateProcess(pi.hProcess, 1);
    CloseHandle(pi.hThread);
    return ok ? 0 : bfail(err, errlen, "could not tie the background copy to this program");
}

static int child_ended(child *c, int *exit_code)
{
    DWORD code = 0;
    if (WaitForSingleObject(c->process, (DWORD)(LOOK_EVERY_S * 1000)) == WAIT_TIMEOUT) return 0;
    GetExitCodeProcess(c->process, &code);
    *exit_code = code < 3 ? (int)code : -1; /* abort() ends with 3, a crash with something large */
    return 1;
}

static int known(const child *c, DWORD id)
{
    for (int i = 0; i < c->n; i++)
        if (c->ids[i] == id) return 1;
    return 0;
}

/* Windows freezes threads, not programs. One of them may be starting another
 * just now, so this looks again until there is nothing new. */
static void child_freeze(child *c)
{
    for (int found = 1; found;) {
        THREADENTRY32 t;
        HANDLE all = CreateToolhelp32Snapshot(TH32CS_SNAPTHREAD, 0);
        found = 0;
        if (all == INVALID_HANDLE_VALUE) return;
        t.dwSize = sizeof(t);
        for (BOOL more = Thread32First(all, &t); more; more = Thread32Next(all, &t)) {
            if (t.th32OwnerProcessID != c->pid || known(c, t.th32ThreadID)) continue;
            if (c->n == c->max) {
                int max = c->max ? 2 * c->max : 64;
                HANDLE *h = (HANDLE *)realloc(c->frozen, (size_t)max * sizeof(*h));
                if (h) c->frozen = h;
                DWORD *d = (DWORD *)realloc(c->ids, (size_t)max * sizeof(*d));
                if (d) c->ids = d;
                if (!h || !d) break;
                c->max = max;
            }
            HANDLE h = OpenThread(THREAD_SUSPEND_RESUME, FALSE, t.th32ThreadID);
            if (!h) continue; /* it has ended */
            if (SuspendThread(h) == (DWORD)-1) {
                CloseHandle(h);
                continue;
            }
            c->ids[c->n] = t.th32ThreadID;
            c->frozen[c->n++] = h;
            found = 1;
        }
        CloseHandle(all);
    }
}

static void child_thaw(child *c)
{
    for (int i = 0; i < c->n; i++) {
        ResumeThread(c->frozen[i]);
        CloseHandle(c->frozen[i]);
    }
    c->n = 0;
}

static void child_free(child *c)
{
    child_thaw(c);
    if (c->process) CloseHandle(c->process);
    if (c->job) CloseHandle(c->job); /* ends the copy if it is still there */
    free(c->frozen);
    free(c->ids);
}

#else /* POSIX */

/* A lock on a file, which the system drops when a program ends. The file is
 * /tmp/NAME-UID: /tmp and not $TMPDIR, with which two sessions of one user
 * could miss each other. Anyone can make something of that name there first,
 * and the pause would be off. Then the file is .NAME in the home folder, where
 * only this user writes. And once that one is there it is used as well,
 * whoever has /tmp's: the other user may have given the name back since, and
 * a session from before would be missed. */
struct an_busy {
    int fd[2]; /* in /tmp, at home; -1 for one that is not used */
};

/* The file to lock, if it is a plain one of this user's. */
static int busy_file(const char *path, int make)
{
    struct stat st;
    int fd = open(path, O_RDWR | (make ? O_CREAT : 0) | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0600);
    if (fd >= 0 && fstat(fd, &st) == 0 && S_ISREG(st.st_mode) && st.st_uid == getuid()) return fd;
    if (fd >= 0) close(fd);
    return -1;
}

an_busy *an_busy_open(const char *name)
{
    char path[1200];
    an_busy *b = (an_busy *)calloc(1, sizeof(*b));
    if (!b) return NULL;
    int n = snprintf(path, sizeof(path), "/tmp/%s-%lu", name, (unsigned long)getuid());
    b->fd[0] = n < (int)sizeof(path) ? busy_file(path, 1) : -1;
    const struct passwd *pw = getpwuid(getuid());
    n = pw && pw->pw_dir && pw->pw_dir[0] == '/' ? snprintf(path, sizeof(path), "%s/.%s", pw->pw_dir, name) : -1;
    b->fd[1] = n > 0 && n < (int)sizeof(path) ? busy_file(path, b->fd[0] < 0) : -1;
    if (b->fd[0] >= 0 || b->fd[1] >= 0) return b;
    free(b);
    return NULL;
}

void an_busy_close(an_busy *b)
{
    if (!b) return;
    for (int k = 0; k < 2; k++)
        if (b->fd[k] >= 0) close(b->fd[k]);
    free(b);
}

void an_busy_begin(an_busy *b)
{
    /* an_busy_anyone holds it for a moment now and then */
    for (int k = 0; b && k < 2; k++)
        for (int i = 0; b->fd[k] >= 0 && i < 20 && flock(b->fd[k], LOCK_SH | LOCK_NB) != 0; i++) an_sleep_s(0.002);
}

void an_busy_end(an_busy *b)
{
    for (int k = 0; b && k < 2; k++)
        if (b->fd[k] >= 0) flock(b->fd[k], LOCK_UN);
}

int an_busy_anyone(an_busy *b)
{
    for (int k = 0; b && k < 2; k++) {
        if (b->fd[k] < 0) continue;
        if (flock(b->fd[k], LOCK_EX | LOCK_NB) != 0) {
            if (errno == EWOULDBLOCK) return 1;
        } else flock(b->fd[k], LOCK_UN);
    }
    return 0;
}

int an_background_child(void) { return getenv(MARK) != NULL; }

struct child {
    pid_t pid;
    int over;
};

/* Ctrl-C and the like reach a frozen program only once it goes on, and then
 * nobody is left to wake it. Linux takes care of that by itself (below). */
static volatile sig_atomic_t g_child;
static void take_along(int sig)
{
    if (g_child > 0) kill((pid_t)g_child, SIGKILL);
    signal(sig, SIG_DFL);
    raise(sig);
}

static int child_start(child *c, char **argv, char *err, size_t errlen)
{
    char path[4096] = "/proc/self/exe";
    pid_t parent = getpid();
    signal(SIGPIPE, SIG_IGN); /* "| head" may stop reading; that is no reason to lose the work, nor is it on Windows */
#if defined(__APPLE__)
    uint32_t len = sizeof(path);
    if (_NSGetExecutablePath(path, &len) != 0) return bfail(err, errlen, "could not find this program to start it again");
#endif
    c->pid = fork();
    if (c->pid < 0) return bfail(err, errlen, "could not start the background copy of this program");
    if (c->pid == 0) {
#if defined(__linux__)
        prctl(PR_SET_PDEATHSIG, SIGKILL);
#endif
        if (getppid() != parent || setenv(MARK, "1", 1) != 0) _exit(126);
        /* a fixed value: nice(19) would add to what the program was started with, and one
         * started at a raised priority would not give way */
        if (setpriority(PRIO_PROCESS, 0, 19) != 0) { /* then at the usual priority */
        }
        execv(path, argv);
        _exit(126);
    }
    g_child = (sig_atomic_t)c->pid;
    signal(SIGINT, take_along);
    signal(SIGTERM, take_along);
    signal(SIGHUP, take_along);
    return 0;
}

static int child_ended(child *c, int *exit_code)
{
    int st = 0;
    pid_t got = waitpid(c->pid, &st, WNOHANG);
    if (got == 0 || (got < 0 && errno == EINTR)) {
        an_sleep_s(LOOK_EVERY_S);
        return 0;
    }
    c->over = 1;
    g_child = 0;
    *exit_code = got == c->pid && WIFEXITED(st) && WEXITSTATUS(st) < 3 ? WEXITSTATUS(st) : -1;
    return 1;
}

static void child_freeze(child *c) { kill(c->pid, SIGSTOP); }
static void child_thaw(child *c)
{
    if (!c->over) kill(c->pid, SIGCONT);
}
static void child_free(child *c) { (void)c; }

#endif

int an_background_run(char **argv, an_busy *b, void (*on_pause)(int paused), int *exit_code, char *err, size_t errlen)
{
    child c;
    int frozen = 0;
    double last_busy = 0;
    memset(&c, 0, sizeof(c));
    fflush(NULL); /* or both copies would print what is still waiting to be printed */
    if (child_start(&c, argv, err, errlen) != 0) {
        child_free(&c);
        return -1;
    }
    while (!child_ended(&c, exit_code)) {
        int busy = an_busy_anyone(b);
        if (busy) last_busy = an_now_s();
        if (busy && !frozen) child_freeze(&c);
        else if (!busy && frozen && an_now_s() - last_busy >= QUIET_S) child_thaw(&c);
        else continue;
        frozen = !frozen;
        if (on_pause) on_pause(frozen);
    }
    child_free(&c);
    return 0;
}
