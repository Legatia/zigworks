/* Internal: gives up, for good, what a process will not need any more. */
#ifndef MEDIATOROS_SANDBOX_H
#define MEDIATOROS_SANDBOX_H

#include <stddef.h>

/* What the operating system now enforces, whatever happens inside this
 * process: a bug in a tool, or in the model runtime it calls. */
typedef struct {
    int reads;    /* only the given paths can be opened */
    int writes;   /* no file can be created, changed or deleted (Windows: hardly any) */
    int programs; /* this process can start no other program (Windows: it could ask a service to) */
    int network;  /* no connection can be made */
    char note[600]; /* why something is not enforced, or "" */
} an_sandbox_state;

/* From here on, opening files is limited to reading what is at or under
 * paths; n < 0 means reading anything. Files that are open already stay
 * usable. Does as much as the platform can and says what that was:
 *
 *   Linux    all four, with Landlock and seccomp; writes and reads need a
 *            5.13 kernel with Landlock switched on. A "deny" inside an
 *            allowed folder is not passed on: only the daemon's own check
 *            holds that
 *   Windows  programs (a job object) and writes (low integrity: only the few
 *            places meant for sandboxed programs stay open to it)
 *   macOS    nothing yet
 */
void an_sandbox_enter(const char *const *paths, int n, an_sandbox_state *out);

#endif
