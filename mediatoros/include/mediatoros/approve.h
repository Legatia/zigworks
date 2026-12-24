/* mediatoros/approve.h - a person answers the calls that a policy marks "ask".
 *
 * Two files in one folder: the daemon adds questions to requests.jsonl, the
 * person's commands (`mediatoros approvals`, `mediatoros approve`) add answers to
 * answers.jsonl. An answer is for one call with exactly the arguments shown,
 * and for nothing after it.
 *
 * Who can write to the folder can approve. The agent reaches the daemon only
 * through its standard input, but a program that runs as the same user is not
 * kept out. On Linux and macOS a folder or file in it that other users can
 * write to is refused.
 */
#ifndef MEDIATOROS_APPROVE_H
#define MEDIATOROS_APPROVE_H

#include "mediatoros/tools.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct an_approvals an_approvals;

/* The daemon's side. Creates the folder and files that are missing. */
an_approvals *an_approvals_open(const char *dir, double timeout_s, char *err, size_t errlen);
void an_approvals_close(an_approvals *a);
/* An an_approve_fn; user is the an_approvals. Waits for an answer, and gives
 * none after the timeout. */
an_answer an_approvals_ask(void *user, const an_approval *q);

/* The person's side: calls fn for every question that still waits, oldest
 * first, with its record: id, agent, tool, does, capability, scope, path
 * (where scope leads, if that is somewhere else), arguments, expires.
 * Returns how many, or -1 with a message. */
int an_approvals_pending(const char *dir, void (*fn)(void *user, const an_json *q), void *user, char *err, size_t errlen);
/* Answers one, and waits up to a few seconds for the daemon to take it.
 * Returns 0, or -1 with a message. */
int an_approvals_answer(const char *dir, const char *id, int yes, char *err, size_t errlen);

/* Adds s with everything but plain ASCII written as \u{...}, so that text
 * from an agent cannot hide or reorder what a person sees in a terminal. */
void an_sb_plain(an_sb *sb, const char *s, size_t len);

#ifdef __cplusplus
}
#endif
#endif
