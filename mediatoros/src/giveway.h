/* Internal: long work that gives way to whoever is waiting for a model.
 *
 * A training step can take many seconds, far longer than anyone wants to wait
 * for an answer, and it cannot be interrupted from the inside. So the work
 * runs in a second copy of this program, at the lowest priority, and the
 * system freezes that copy while a model is in use. It keeps its memory and
 * goes on where it was. This needs nothing from the library that trains, and
 * if that library crashes, nothing else goes down with it. */
#ifndef MEDIATOROS_GIVEWAY_H
#define MEDIATOROS_GIVEWAY_H

#include <stddef.h>

/* "Someone is waiting for a model." Any number of programs of one user can
 * say so at the same time, and it ends by itself when the program does. */
typedef struct an_busy an_busy;

/* Tests use one of their own, or they would pause a training that is running
 * on the same machine and be held up by a chat. For the command it is taken
 * from $MEDIATOROS_BUSY_NAME. */
#define AN_BUSY_NAME "mediatoros-busy"

/* NULL if the system does not allow it; the others then do nothing. Has to be
 * called before an_sandbox_enter, the others work after it. */
an_busy *an_busy_open(const char *name);
void an_busy_close(an_busy *b);
void an_busy_begin(an_busy *b); /* not nested */
void an_busy_end(an_busy *b);
int an_busy_anyone(an_busy *b); /* 1 while any program is between the two. Not for one that is itself */

/* Is this the second copy? */
int an_background_child(void);

/* Starts the second copy with the same command line, freezes it whenever
 * an_busy_anyone, and returns when it has ended. If this program is ended, so
 * is the copy; if whoever reads its output ends, it goes on. on_pause (may be
 * NULL) hears of each change. Returns 0 with the copy's exit code, which is -1
 * if it crashed, or -1 with a message if it could not be started. */
int an_background_run(char **argv, an_busy *b, void (*on_pause)(int paused), int *exit_code, char *err, size_t errlen);

#endif
