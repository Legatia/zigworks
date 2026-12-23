/* Internal: the few thread operations the core needs, on Windows and POSIX. */
#ifndef MEDIATOROS_THREADS_H
#define MEDIATOROS_THREADS_H

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
typedef HANDLE an_thread;
typedef CRITICAL_SECTION an_mutex;
typedef CONDITION_VARIABLE an_cond;
typedef SRWLOCK an_static_lock;
#define AN_STATIC_LOCK SRWLOCK_INIT
#else
#include <pthread.h>
typedef pthread_t an_thread;
typedef pthread_mutex_t an_mutex;
typedef pthread_cond_t an_cond;
typedef pthread_mutex_t an_static_lock;
#define AN_STATIC_LOCK PTHREAD_MUTEX_INITIALIZER
#endif

/* Returns 0, or -1 if no thread could be started. */
int an_thread_start(an_thread *t, void (*fn)(void *), void *arg);
void an_thread_join(an_thread *t);

void an_mutex_init(an_mutex *m);
void an_mutex_free(an_mutex *m);
void an_mutex_lock(an_mutex *m);
void an_mutex_unlock(an_mutex *m);

/* One that needs no init: static an_static_lock L = AN_STATIC_LOCK; */
void an_static_lock_take(an_static_lock *l);
void an_static_lock_drop(an_static_lock *l);

/* Waits may end early for no reason: check the condition again in a loop. */
void an_cond_init(an_cond *c);
void an_cond_free(an_cond *c);
void an_cond_wait(an_cond *c, an_mutex *m, double seconds); /* at most this long, and never over a second */
void an_cond_wake_all(an_cond *c);

void an_sleep_s(double seconds);

#endif
