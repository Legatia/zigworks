#if defined(__linux__)
#define _GNU_SOURCE
#endif

#include "sandbox.h"

#include "mediatoros/json.h"

#include <stdio.h>
#include <string.h>

static void add_note(an_sandbox_state *s, const char *what)
{
    size_t n = strlen(s->note);
    snprintf(s->note + n, sizeof(s->note) - n, "%s%s", n ? "; " : "", what);
}

/* ---------- Linux -------------------------------------------------------- */

#if defined(__linux__)

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

#include <linux/audit.h>
#include <linux/filter.h>
#include <linux/seccomp.h>

/* Landlock, from the kernel's uapi/linux/landlock.h. Written out here because
 * the header of the build machine is often older than the kernel it runs on. */
#define SYS_LL_CREATE 444
#define SYS_LL_ADD 445
#define SYS_LL_RESTRICT 446
#define LL_VERSION 1u
#define LL_RULE_PATH 1
#define LL_TSYNC (1u << 3)
#define LL_FS_READ_FILE (1ull << 2)
#define LL_FS_READ_DIR (1ull << 3)

struct ll_ruleset {
    uint64_t fs, net, scoped;
};
struct ll_path {
    uint64_t allowed;
    int32_t fd;
} __attribute__((packed));

/* All rights that exist for files at each version of the interface. */
static uint64_t ll_files(long abi)
{
    int bits = abi >= 9 ? 17 : abi >= 5 ? 16 : abi >= 3 ? 15 : abi >= 2 ? 14 : 13;
    return (1ull << bits) - 1;
}

static int landlock(const char *const *paths, int n, an_sandbox_state *out)
{
    long abi = syscall(SYS_LL_CREATE, NULL, (size_t)0, LL_VERSION);
    if (abi < 1) {
        add_note(out, "this kernel has no Landlock, or it is switched off");
        return -1;
    }
    struct ll_ruleset r = {ll_files(abi), abi >= 4 ? 3 : 0, abi >= 6 ? 3 : 0};
    size_t size = abi >= 6 ? 24 : abi >= 4 ? 16 : 8;
    int fd = (int)syscall(SYS_LL_CREATE, &r, size, 0u), rc = 0;
    if (fd < 0) {
        add_note(out, "Landlock refused the rules");
        return -1;
    }
    const char *all = "/";
    for (int i = 0; i < (n < 0 ? 1 : n) && rc == 0; i++) {
        const char *path = n < 0 ? all : paths[i];
        struct stat st;
        struct ll_path p = {LL_FS_READ_FILE | LL_FS_READ_DIR, open(path, O_PATH | O_CLOEXEC)};
        if (p.fd < 0) { /* not there: nothing to allow, and it stays closed if it appears later */
            char msg[200];
            snprintf(msg, sizeof(msg), "%s does not exist, so it stays closed until a restart", path);
            add_note(out, msg);
            continue;
        }
        if (fstat(p.fd, &st) != 0 || !S_ISDIR(st.st_mode)) p.allowed = LL_FS_READ_FILE;
        rc = (int)syscall(SYS_LL_ADD, fd, LL_RULE_PATH, &p, 0u);
        close(p.fd);
    }
    /* threads that exist already have to be told as well, which old versions cannot */
    if (rc == 0) rc = (int)syscall(SYS_LL_RESTRICT, fd, abi >= 8 ? LL_TSYNC : 0u);
    if (rc != 0) add_note(out, "Landlock refused the rules");
    close(fd);
    if (rc == 0 && abi < 8) {
        struct stat st;
        if (stat("/proc/self/task", &st) != 0 || st.st_nlink > 3) { /* two for the folder, one for this thread */
            add_note(out, "threads started earlier can still open files: this kernel cannot limit them");
            return -1;
        }
    }
    return rc;
}

#if defined(__x86_64__)
#define THIS_ARCH AUDIT_ARCH_X86_64
#elif defined(__aarch64__)
#define THIS_ARCH AUDIT_ARCH_AARCH64
#elif defined(__riscv) && __riscv_xlen == 64
#define THIS_ARCH AUDIT_ARCH_RISCV64
#endif

/* No new programs, no sockets, none of the calls that reach into other
 * processes or get around a filter like this one, and the changes to files
 * that Landlock knows nothing about: who may use them, when they were
 * changed, their attributes, and (in its first two versions) their length. */
static int filter_calls(void)
{
#if defined(THIS_ARCH)
#define NO(nr) BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, (nr), 0, 1), BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM)
    struct sock_filter code[] = {
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 4), /* seccomp_data.arch */
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, THIS_ARCH, 1, 0),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM), /* calls numbered as on another processor */
        BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 0), /* seccomp_data.nr */
#if defined(__x86_64__)
        BPF_JUMP(BPF_JMP | BPF_JGE | BPF_K, 0x40000000, 0, 1), /* the x32 numbers for the same calls */
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM),
#endif
        NO(SYS_execve), NO(SYS_execveat), NO(SYS_socket), NO(SYS_ptrace), NO(SYS_process_vm_readv),
        NO(SYS_process_vm_writev), NO(425 /* io_uring_setup */), NO(438 /* pidfd_getfd */), NO(SYS_bpf),
        /* the socket that standard input may be cannot be pointed elsewhere, nor a pair made for that */
        NO(SYS_socketpair), NO(SYS_connect), NO(SYS_bind), NO(SYS_listen),
#if defined(SYS_chmod)
        NO(SYS_chmod), NO(SYS_chown), NO(SYS_lchown), NO(SYS_utime), NO(SYS_utimes), NO(SYS_futimesat),
#endif
        NO(SYS_fchmod), NO(SYS_fchmodat), NO(452 /* fchmodat2 */), NO(SYS_fchown), NO(SYS_fchownat), NO(SYS_utimensat),
        NO(SYS_setxattr), NO(SYS_lsetxattr), NO(SYS_fsetxattr), NO(463 /* setxattrat */), NO(SYS_removexattr),
        NO(SYS_lremovexattr), NO(SYS_fremovexattr), NO(466 /* removexattrat */), NO(469 /* file_setattr */),
        NO(SYS_truncate),
        /* its flags are out of a filter's reach; programs fall back to openat */
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, 437 /* openat2 */, 0, 1), BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | ENOSYS),
        /* opening "for reading" can still empty a file */
#if defined(SYS_open)
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_open, 0, 4), BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 16 + 8 * 1),
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, O_TRUNC, 0, 1), BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
#endif
        BPF_JUMP(BPF_JMP | BPF_JEQ | BPF_K, SYS_openat, 0, 3), BPF_STMT(BPF_LD | BPF_W | BPF_ABS, 16 + 8 * 2),
        BPF_JUMP(BPF_JMP | BPF_JSET | BPF_K, O_TRUNC, 0, 1), BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ERRNO | EPERM),
        BPF_STMT(BPF_RET | BPF_K, SECCOMP_RET_ALLOW),
    };
#undef NO
    struct sock_fprog prog = {(unsigned short)(sizeof(code) / sizeof(code[0])), code};
    return syscall(SYS_seccomp, SECCOMP_SET_MODE_FILTER, SECCOMP_FILTER_FLAG_TSYNC, &prog) == 0 ? 0 : -1;
#else
    return -1;
#endif
}

/* Can the start of what is there be read? For a folder, its list of names. */
static int opens(const char *path)
{
    int fd = open(path, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC);
    if (fd >= 0) close(fd);
    return fd >= 0;
}

void an_sandbox_enter(const char *const *paths, int n, an_sandbox_state *out)
{
    unsigned long long before = 0;
    memset(out, 0, sizeof(*out));
    for (int i = 0; i < n && i < 64; i++)
        if (opens(paths[i])) before |= 1ull << i;
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) {
        add_note(out, "this kernel does not let a process give up rights");
        return;
    }
    int files = landlock(paths, n, out) == 0, calls = filter_calls() == 0;
    out->reads = files;
    out->writes = files && calls; /* each stops some of the ways */
    out->programs = out->network = calls;
    if (!calls) add_note(out, "this kernel or processor has no filter for system calls that fits");
    for (int i = 0; i < n && i < 64; i++) /* the rules do not hold on some, such as Windows drives under WSL */
        if ((before >> i & 1) && !opens(paths[i])) {
            char msg[200];
            snprintf(msg, sizeof(msg), "%s is on a file system that Landlock cannot open up again, so it cannot be read; "
                     "--sandbox off would allow it", paths[i]);
            add_note(out, msg);
        }
}

/* ---------- Windows ------------------------------------------------------ */

#elif defined(_WIN32)

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

/* Below "medium", where people's files are, a process cannot write to them. */
static int lower_integrity(void)
{
    SID_IDENTIFIER_AUTHORITY auth = {SECURITY_MANDATORY_LABEL_AUTHORITY};
    TOKEN_MANDATORY_LABEL label;
    HANDLE token;
    PSID low = NULL;
    BOOL ok = FALSE;
    if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_DEFAULT | TOKEN_QUERY, &token)) return -1;
    if (AllocateAndInitializeSid(&auth, 1, SECURITY_MANDATORY_LOW_RID, 0, 0, 0, 0, 0, 0, 0, &low)) {
        memset(&label, 0, sizeof(label));
        label.Label.Attributes = SE_GROUP_INTEGRITY;
        label.Label.Sid = low;
        ok = SetTokenInformation(token, TokenIntegrityLevel, &label, (DWORD)(sizeof(label) + GetLengthSid(low)));
        FreeSid(low);
    }
    CloseHandle(token);
    return ok ? 0 : -1;
}

/* A job that has room for this process and no other. */
static int no_programs(void)
{
    JOBOBJECT_BASIC_LIMIT_INFORMATION lim;
    HANDLE job = CreateJobObjectW(NULL, NULL);
    if (!job) return -1;
    memset(&lim, 0, sizeof(lim));
    lim.LimitFlags = JOB_OBJECT_LIMIT_ACTIVE_PROCESS;
    lim.ActiveProcessLimit = 1;
    BOOL ok = SetInformationJobObject(job, JobObjectBasicLimitInformation, &lim, sizeof(lim)) &&
              AssignProcessToJobObject(job, GetCurrentProcess());
    CloseHandle(job); /* the job lives on with the process in it, and nobody can change it any more */
    return ok ? 0 : -1;
}

void an_sandbox_enter(const char *const *paths, int n, an_sandbox_state *out)
{
    (void)paths;
    (void)n;
    memset(out, 0, sizeof(*out));
    out->programs = no_programs() == 0;
    out->writes = lower_integrity() == 0;
    add_note(out, "Windows does not let a running process give up reading files or using the network");
}

#else

void an_sandbox_enter(const char *const *paths, int n, an_sandbox_state *out)
{
    (void)paths;
    (void)n;
    memset(out, 0, sizeof(*out));
    add_note(out, "not done yet for this operating system");
}

#endif
