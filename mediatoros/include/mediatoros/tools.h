/* mediatoros/tools.h - the interface agents use: typed tools behind a
 * default-deny permission policy, every decision audited.
 *
 * Each tool declares the capability it needs ("fs.read", "infer.run", ...)
 * and, when it touches a path, which argument carries it. A call runs only
 * if the calling agent holds a grant for that capability and scope.
 *
 * Decision rule:
 *   1. No policy for the agent, or no matching grant: deny.
 *   2. Among matching grants the most specific wins: longer path scope
 *      first, then exact capability over "ns.*" over "*".
 *   3. Equally specific grants: the most restrictive effect wins
 *      (deny, then ask, then allow).
 *   4. A path is judged under every name that can be found for it: as
 *      written, with links followed, and as part of any "deny" or "ask"
 *      folder that turns out to be one of the folders it goes through. The
 *      strictest answer counts.
 *
 * This layer decides and records, inside this process. `mediatoros serve` also has
 * the operating system hold the process to what the policy can ever allow, as
 * far as the platform offers that (src/sandbox.h).
 */
#ifndef MEDIATOROS_TOOLS_H
#define MEDIATOROS_TOOLS_H

#include "mediatoros/backend.h"

#ifdef __cplusplus
extern "C" {
#endif

#define AN_MAX_GRANTS 32
#define AN_MAX_AGENTS 8
#define AN_MAX_PARAMS 6
#define AN_SCOPE_MAX 512

typedef enum { AN_ALLOW = 0, AN_ASK = 1, AN_DENY = 2 } an_effect;

typedef struct {
    char capability[48];
    char scope[AN_SCOPE_MAX]; /* normalised absolute path, or empty for "any" */
    char real[AN_SCOPE_MAX];  /* where scope leads once links are followed; see an_policy_resolve */
    an_effect effect;
} an_grant;

typedef struct {
    char agent[48];
    int n_grants;
    an_grant grants[AN_MAX_GRANTS];
} an_agent_policy;

typedef struct {
    int n_agents;
    an_agent_policy agents[AN_MAX_AGENTS];
} an_policy_set;

const char *an_effect_name(an_effect e);
/* Strict: unknown, misspelled or repeated keys, a scope that is not an
 * absolute path, and wildcards other than "*" and "ns.*" are all errors. A
 * grant covers any path only if it has no "scope" key. On error out is left
 * empty, which denies everything. */
int an_policy_from_json(const an_json *j, an_policy_set *out, char *err, size_t errlen);
/* Follows the links in every scope, once, so a grant on a folder that is
 * itself a link works. A link changed later is not followed again: what it
 * then leads to is not covered. On error the set is left empty. */
int an_policy_resolve(an_policy_set *set, char *err, size_t errlen);
/* scope may be NULL or "" for capabilities that are not tied to a path. */
an_effect an_policy_decide(const an_policy_set *set, const char *agent, const char *capability, const char *scope);

/* Brings an absolute path of this platform into the form scopes are compared
 * in, without touching the file system: collapses "//" and ".", resolves "..",
 * and on Windows turns "d:\x" into "D:/x". Returns 0, or -1 if the path is not
 * absolute, does not fit, or is of a kind src/files.h says is refused.
 *
 * On Windows paths are compared ignoring case. In a folder set to be case
 * sensitive, a grant on "x" therefore also covers a neighbour named "X". */
int an_path_normalize(const char *in, char *out, size_t outlen);

typedef enum { AN_T_STRING, AN_T_INT, AN_T_NUMBER, AN_T_BOOL, AN_T_INT_ARRAY } an_ptype;

typedef struct {
    const char *name;
    an_ptype type;
    int required;
    const char *description;
} an_param;

typedef struct {
    const an_system *system; /* machine the daemon manages */
    const an_backend *backend; /* runs infer.generate, together with model; NULL if none is loaded */
    void *model;
    void (*in_use)(void *user, int yes); /* hears when the model starts and stops working. May be NULL */
    void *in_use_user;
    const char *path;        /* resolved path for the current call, when the tool has a scope */
    const struct an_fs_node *file; /* and which file that was when the policy was asked (src/files.h) */
} an_tool_ctx;

typedef int (*an_tool_fn)(an_tool_ctx *ctx, const an_json *args, an_sb *result, char *err, size_t errlen);

typedef struct {
    const char *name;
    const char *description;
    const char *capability;
    const char *scope_param; /* string argument holding the path, or NULL */
    int n_params;
    an_param params[AN_MAX_PARAMS];
    an_tool_fn fn;
} an_tool;

typedef enum {
    AN_CALL_OK = 0,
    AN_CALL_UNKNOWN_TOOL,
    AN_CALL_BAD_ARGS,
    AN_CALL_DENIED,
    AN_CALL_NEEDS_APPROVAL,
    AN_CALL_FAILED
} an_call_status;

/* Takes the record of one decision. 0 when it is kept. Anything else when it
 * could not be, as on a full disk: then that call is not answered, and no
 * later one is (audit_lost below). */
typedef int (*an_audit_fn)(void *user, const char *json_line);

/* A call that a grant marks "ask", put to a person. */
typedef struct {
    const char *agent, *tool, *does, *capability;
    const char *scope; /* the path as the agent wrote it, normalised; NULL if the tool takes none */
    const char *path;  /* where that leads */
    const an_json *args;
} an_approval;
typedef enum { AN_ANSWER_NONE = 0, AN_ANSWER_YES, AN_ANSWER_NO } an_answer;
typedef an_answer (*an_approve_fn)(void *user, const an_approval *q);

typedef struct {
    const an_tool *const *tools;
    int n_tools;
    const an_policy_set *policy;
    const char *agent; /* set by whoever launches the daemon, never by the client */
    an_audit_fn audit;
    void *audit_user;
    int audit_lost; /* a record could not be kept; every call fails from then on */
    an_approve_fn approve; /* NULL: calls marked "ask" are turned down */
    void *approve_user;
    an_tool_ctx ctx;
} an_toolbox;

/* Sets up a toolbox with the built-in tools. */
void an_toolbox_init(an_toolbox *tb, const an_policy_set *policy, const char *agent, const an_system *system);
/* Every grant has to concern some tool, or this returns -1 with a message. A
 * "deny" on a misspelled capability would otherwise load and do nothing. */
int an_toolbox_check_policy(const an_toolbox *tb, char *err, size_t errlen);
an_call_status an_toolbox_call(an_toolbox *tb, const char *name, const an_json *args, an_sb *result, char *err,
                               size_t errlen);
/* The paths the agent's policy lets some tool read, asked for or not, as they
 * are on disk (after an_policy_resolve). Returns how many, or -1 if there is
 * no limit. out needs room for AN_MAX_GRANTS. */
int an_toolbox_read_paths(const an_toolbox *tb, const char **out);
void an_toolbox_list_json(const an_toolbox *tb, an_sb *sb);

/* ---------- JSON-RPC 2.0, one request per line ------------------------ */

typedef struct {
    an_toolbox *tb;
} an_rpc;

/* Handles one request. Appends the response to out, without a trailing
 * newline; leaves out untouched for notifications. */
void an_rpc_handle(an_rpc *r, const char *line, size_t len, an_sb *out);

#ifdef __cplusplus
}
#endif
#endif
