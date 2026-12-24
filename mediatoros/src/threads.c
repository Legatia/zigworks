#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE 1
#if defined(__APPLE__)
#define _DARWIN_C_SOURCE 1
#endif
#endif

#include "threads.h"

#include <stdlib.h>

#if defined(_WIN32)
#include <process.h>
#else
#include <time.h>
#endif

typedef struct {
    void (*fn)(void *);
    void *arg;
} start_info;

#if defined(_WIN32)
static unsigned __stdcall entry(void *p)
#else
static void *entry(void *p)
#endif
{
    start_info s = *(start_info *)p;
    free(p);
    s.fn(s.arg);
    return 0;
}

int an_thread_start(an_thread *t, void (*fn)(void *), void *arg)
{
    start_info *s = (start_info *)malloc(sizeof(*s));
    int ok = 0;
    if (!s) return -1;
    s->fn = fn;
    s->arg = arg;
#if defined(_WIN32)
    *t = (HANDLE)_beginthreadex(NULL, 0, entry, s, 0, NULL);
    ok = *t != NULL;
#else
    ok = pthread_create(t, NULL, entry, s) == 0;
#endif
    if (!ok) free(s);
    return ok ? 0 : -1;
}

/* no wait is longer than this, so a changed system clock cannot stall one */
static double clip(double seconds) { return seconds > 0 ? (seconds < 1.0 ? seconds : 1.0) : 0.0; }

#if defined(_WIN32)
void an_thread_join(an_thread *t)
{
    WaitForSingleObject(*t, INFINITE);
    CloseHandle(*t);
}
void an_mutex_init(an_mutex *m) { InitializeCriticalSection(m); }
void an_mutex_free(an_mutex *m) { DeleteCriticalSection(m); }
void an_mutex_lock(an_mutex *m) { EnterCriticalSection(m); }
void an_mutex_unlock(an_mutex *m) { LeaveCriticalSection(m); }
void an_cond_init(an_cond *c) { InitializeConditionVariable(c); }
void an_cond_free(an_cond *c) { (void)c; }
void an_static_lock_take(an_static_lock *l) { AcquireSRWLockExclusive(l); }
void an_static_lock_drop(an_static_lock *l) { ReleaseSRWLockExclusive(l); }
void an_cond_wait(an_cond *c, an_mutex *m, double seconds)
{
    SleepConditionVariableCS(c, m, (DWORD)(clip(seconds) * 1000.0 + 0.999));
}
void an_cond_wake_all(an_cond *c) { WakeAllConditionVariable(c); }
void an_sleep_s(double seconds) { Sleep(seconds > 0 ? (DWORD)(seconds * 1000.0 + 0.999) : 0); }
#else
void an_thread_join(an_thread *t) { pthread_join(*t, NULL); }
void an_mutex_init(an_mutex *m) { pthread_mutex_init(m, NULL); }
void an_mutex_free(an_mutex *m) { pthread_mutex_destroy(m); }
void an_mutex_lock(an_mutex *m) { pthread_mutex_lock(m); }
void an_mutex_unlock(an_mutex *m) { pthread_mutex_unlock(m); }
void an_cond_init(an_cond *c) { pthread_cond_init(c, NULL); }
void an_cond_free(an_cond *c) { pthread_cond_destroy(c); }
void an_static_lock_take(an_static_lock *l) { pthread_mutex_lock(l); }
void an_static_lock_drop(an_static_lock *l) { pthread_mutex_unlock(l); }
void an_cond_wait(an_cond *c, an_mutex *m, double seconds)
{
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    long ns = ts.tv_nsec + (long)(clip(seconds) * 1e9);
    ts.tv_sec += ns / 1000000000L;
    ts.tv_nsec = ns % 1000000000L;
    pthread_cond_timedwait(c, m, &ts);
}
void an_cond_wake_all(an_cond *c) { pthread_cond_broadcast(c); }
void an_sleep_s(double seconds)
{
    struct timespec ts;
    if (!(seconds > 0)) return;
    ts.tv_sec = (time_t)seconds;
    ts.tv_nsec = (long)((seconds - (double)ts.tv_sec) * 1e9);
    nanosleep(&ts, NULL);
}
#endif
