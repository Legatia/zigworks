/* Microbenchmarks and small platform helpers.
 *
 * Platform status: built and tested on Linux and Windows. The __APPLE__
 * branches compile but have not been run.
 */
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#define _GNU_SOURCE 1 /* O_DIRECT */
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#endif

#include "mediatoros/caps.h"
#include "kernel.h"
#include "threads.h"

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <fcntl.h>
#include <time.h>
#include <unistd.h>
#endif

double an_now_s(void)
{
#if defined(_WIN32)
    LARGE_INTEGER f, c;
    QueryPerformanceFrequency(&f);
    QueryPerformanceCounter(&c);
    return (double)c.QuadPart / (double)f.QuadPart;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
#endif
}

int an_online_cores(void)
{
#if defined(_WIN32)
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    return si.dwNumberOfProcessors > 0 ? (int)si.dwNumberOfProcessors : 1;
#else
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return n > 0 ? (int)n : 1;
#endif
}

/* ---------- running the same job on several threads ------------------- */

/* Runs fn(args[i]) for i in [0, n). A job whose thread cannot be started runs
 * here, after the others. */
static void run_jobs(int n, void (*fn)(void *), void **args)
{
    an_thread *th = (an_thread *)calloc((size_t)n, sizeof(*th));
    char *started = (char *)calloc((size_t)n, 1);
    for (int i = 1; th && started && i < n; i++) started[i] = (char)(an_thread_start(&th[i], fn, args[i]) == 0);
    fn(args[0]);
    for (int i = 1; i < n; i++) {
        if (th && started && started[i]) an_thread_join(&th[i]);
        else fn(args[i]);
    }
    free(th);
    free(started);
}

static int effective_threads(int threads)
{
    int cores = an_online_cores();
    if (threads <= 0 || threads > cores) threads = cores;
    return threads < 1 ? 1 : threads;
}

/* ---------- read bandwidth -------------------------------------------- */

#define BENCH_SECONDS 0.3

typedef struct {
    uint64_t *buf;
    size_t words;
    double rate; /* bytes per second achieved by this thread */
    uint64_t sink;
} bw_arg;

static void bw_worker(void *p)
{
    bw_arg *a = (bw_arg *)p;
    uint64_t acc = 0;
    double t0 = an_now_s(), t1;
    long passes = 0;
    do {
        const uint64_t *b = a->buf;
        uint64_t s = 0;
        for (size_t i = 0; i < a->words; i++) s += b[i];
        acc ^= s;
        passes++;
        t1 = an_now_s();
    } while (t1 - t0 < BENCH_SECONDS);
    a->sink = acc;
    a->rate = (double)passes * (double)a->words * 8.0 / (t1 - t0);
}

double an_bench_read_bandwidth_gbs(size_t bytes, int threads)
{
    threads = effective_threads(threads);
    if (bytes < (size_t)threads * 1024u * 1024u) bytes = (size_t)threads * 1024u * 1024u;
    size_t words = bytes / (size_t)threads / 8u;
    bw_arg *args = (bw_arg *)calloc((size_t)threads, sizeof(bw_arg));
    void **ptrs = (void **)calloc((size_t)threads, sizeof(void *));
    double total = 0.0;
    int ok = args && ptrs;
    for (int i = 0; ok && i < threads; i++) {
        args[i].buf = (uint64_t *)malloc(words * 8u);
        args[i].words = words;
        ptrs[i] = &args[i];
        if (!args[i].buf) ok = 0;
        else
            for (size_t k = 0; k < words; k++) args[i].buf[k] = (uint64_t)k * 0x9E3779B97F4A7C15ull; /* touch pages */
    }
    if (ok) {
        volatile uint64_t keep = 0;
        run_jobs(threads, bw_worker, ptrs);
        for (int i = 0; i < threads; i++) {
            total += args[i].rate;
            keep ^= args[i].sink;
        }
        (void)keep;
    }
    for (int i = 0; args && i < threads; i++) free(args[i].buf);
    free(args);
    free(ptrs);
    return total / 1e9;
}

/* ---------- compute throughput of the reference kernel ----------------- */

enum { KB_N = 16, KB_IN = 256, KB_OUT = 256 }; /* 256 KB of weights: cache resident */

typedef struct {
    float *X, *W, *b, *Y;
    double rate; /* flops per second */
} kb_arg;

static void kb_worker(void *p)
{
    kb_arg *a = (kb_arg *)p;
    double t0 = an_now_s(), t1;
    long calls = 0;
    do {
        for (int r = 0; r < 8; r++) an_linear_f32(a->Y, a->X, a->W, a->b, KB_N, KB_IN, KB_OUT);
        calls += 8;
        t1 = an_now_s();
    } while (t1 - t0 < BENCH_SECONDS);
    a->rate = (double)calls * 2.0 * KB_N * KB_IN * KB_OUT / (t1 - t0);
}

double an_bench_kernel_gflops(int threads)
{
    threads = effective_threads(threads);
    kb_arg *args = (kb_arg *)calloc((size_t)threads, sizeof(kb_arg));
    void **ptrs = (void **)calloc((size_t)threads, sizeof(void *));
    double total = 0.0;
    int ok = args && ptrs;
    for (int i = 0; ok && i < threads; i++) {
        kb_arg *a = &args[i];
        a->X = (float *)malloc(sizeof(float) * KB_N * KB_IN);
        a->W = (float *)malloc(sizeof(float) * KB_IN * KB_OUT);
        a->b = (float *)calloc(KB_OUT, sizeof(float));
        a->Y = (float *)malloc(sizeof(float) * KB_N * KB_OUT);
        ptrs[i] = a;
        if (!a->X || !a->W || !a->b || !a->Y) {
            ok = 0;
            break;
        }
        for (int k = 0; k < KB_N * KB_IN; k++) a->X[k] = (float)((k * 7) % 13) * 0.01f + 0.01f;
        for (int k = 0; k < KB_IN * KB_OUT; k++) a->W[k] = (float)((k * 5) % 11) * 0.001f + 0.001f;
    }
    if (ok) {
        run_jobs(threads, kb_worker, ptrs);
        for (int i = 0; i < threads; i++) total += args[i].rate;
    }
    for (int i = 0; args && i < threads; i++) {
        free(args[i].X);
        free(args[i].W);
        free(args[i].b);
        free(args[i].Y);
    }
    free(args);
    free(ptrs);
    return total / 1e9;
}

/* ---------- storage --------------------------------------------------- */

enum { ST_BLOCK = 8 << 20, ST_BLOCKS = 32 };

#if defined(_WIN32)
typedef HANDLE file_t;
#define NO_FILE INVALID_HANDLE_VALUE
#else
typedef int file_t;
#define NO_FILE (-1)
#endif

/* Opens past the system's file cache. It then only takes whole, aligned blocks. */
static file_t open_uncached(const char *path, int create)
{
#if defined(_WIN32)
    WCHAR w[1024];
    if (!MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, w, 1024)) return NO_FILE;
    return CreateFileW(w, create ? GENERIC_WRITE : GENERIC_READ, 0, NULL, create ? CREATE_NEW : OPEN_EXISTING,
                       FILE_FLAG_NO_BUFFERING | (create ? FILE_FLAG_WRITE_THROUGH : FILE_FLAG_SEQUENTIAL_SCAN), NULL);
#else
    int flags = (create ? O_WRONLY | O_CREAT | O_EXCL : O_RDONLY) | O_CLOEXEC;
#if defined(O_DIRECT)
    flags |= O_DIRECT;
#endif
    int fd = open(path, flags, 0600);
#if defined(F_NOCACHE)
    if (fd >= 0) fcntl(fd, F_NOCACHE, 1);
#endif
    return fd;
#endif
}

static int transfer(file_t f, char *buf, int write_it)
{
#if defined(_WIN32)
    DWORD n = 0;
    return (write_it ? WriteFile(f, buf, ST_BLOCK, &n, NULL) : ReadFile(f, buf, ST_BLOCK, &n, NULL)) && n == ST_BLOCK;
#else
    size_t done = 0;
    while (done < ST_BLOCK) {
        ssize_t n = write_it ? write(f, buf + done, ST_BLOCK - done) : read(f, buf + done, ST_BLOCK - done);
        if (n <= 0) return 0;
        done += (size_t)n;
    }
    return 1;
#endif
}

static int close_file(file_t f, int flush)
{
#if defined(_WIN32)
    int ok = !flush || FlushFileBuffers(f);
    return CloseHandle(f) && ok;
#else
    int ok = !flush || fsync(f) == 0;
    return close(f) == 0 && ok;
#endif
}

static void remove_file(const char *path)
{
#if defined(_WIN32)
    WCHAR w[1024];
    if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, path, -1, w, 1024)) DeleteFileW(w);
#else
    unlink(path);
#endif
}

double an_bench_storage_gbs(const char *dir, char *err, size_t errlen)
{
    char path[900];
    const char *what = NULL;
    double rate = 0.0;
    uint64_t x = 0x9E3779B97F4A7C15ull ^ (uint64_t)(an_now_s() * 1e6);
    int len = snprintf(path, sizeof(path), "%s/mediatoros-storage-test-%08lx.tmp", dir, (unsigned long)(x >> 20 & 0xffffffffu));
    char *raw = (char *)malloc(ST_BLOCK + 4096);
    if (len < 0 || (size_t)len >= sizeof(path) || !raw) {
        if (err && errlen) snprintf(err, errlen, raw ? "the folder's path is too long" : "out of memory");
        free(raw);
        return 0.0;
    }
    char *buf = raw + (4096 - (uintptr_t)raw % 4096) % 4096;
    file_t f = open_uncached(path, 1);
    if (f == NO_FILE) {
        if (err && errlen) snprintf(err, errlen, "cannot make a test file in %s", dir);
        free(raw);
        return 0.0;
    }
    for (int i = 0; i < ST_BLOCKS && !what; i++) {
        /* noise: some drives squeeze anything regular */
        for (size_t k = 0; k + 8 <= ST_BLOCK; k += 8) {
            x ^= x << 13, x ^= x >> 7, x ^= x << 17;
            memcpy(buf + k, &x, 8);
        }
        if (!transfer(f, buf, 1)) what = "cannot write a test file of 256 MB in";
    }
    if (!close_file(f, 1) && !what) what = "cannot write a test file of 256 MB in";
    if (!what) {
        f = open_uncached(path, 0);
        double t0 = an_now_s();
        if (f == NO_FILE) what = "cannot read the test file in";
        for (int i = 0; i < ST_BLOCKS && !what; i++)
            if (!transfer(f, buf, 0)) what = "cannot read the test file in";
        double t = an_now_s() - t0;
        if (f != NO_FILE) close_file(f, 0);
        if (!what && t > 0) rate = (double)ST_BLOCK * ST_BLOCKS / t / 1e9;
    }
    remove_file(path);
    free(raw);
    if (what && err && errlen) snprintf(err, errlen, "%s %s", what, dir);
    return rate;
}
