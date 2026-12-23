/* Tiny test harness: CHECK records a failure and keeps going. */
#ifndef MEDIATOROS_TEST_H
#define MEDIATOROS_TEST_H

#include <math.h>
#include <stdio.h>
#include <string.h>

static int t_checks, t_failures;

/* In front of an absolute path in a policy or a request: "/x" alone means
 * nothing on Windows and is refused there. */
#if defined(_WIN32)
#define ROOT "C:"
#else
#define ROOT ""
#endif

#define CHECK(cond)                                                                 \
    do {                                                                            \
        t_checks++;                                                                 \
        if (!(cond)) {                                                              \
            t_failures++;                                                           \
            fprintf(stderr, "%s:%d: CHECK failed: %s\n", __FILE__, __LINE__, #cond); \
        }                                                                           \
    } while (0)

#define CHECK_NEAR(a, b, rel)                                                                        \
    do {                                                                                             \
        double t_a = (a), t_b = (b);                                                                 \
        double t_scale = fabs(t_a) > fabs(t_b) ? fabs(t_a) : fabs(t_b);                              \
        t_checks++;                                                                                  \
        if (!(fabs(t_a - t_b) <= (rel) * (t_scale > 1e-300 ? t_scale : 1e-300))) {                   \
            t_failures++;                                                                            \
            fprintf(stderr, "%s:%d: CHECK_NEAR failed: %s = %.12g, %s = %.12g\n", __FILE__, __LINE__, \
                    #a, t_a, #b, t_b);                                                               \
        }                                                                                            \
    } while (0)

#define FAIL(msg)                                                    \
    do {                                                             \
        t_checks++;                                                  \
        t_failures++;                                                \
        fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, (msg)); \
    } while (0)

static int t_report(const char *name)
{
    printf("%s: %d checks, %d failed\n", name, t_checks, t_failures);
    return t_failures ? 1 : 0;
}

#endif
