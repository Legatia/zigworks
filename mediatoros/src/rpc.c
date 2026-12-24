/* JSON-RPC 2.0 over lines of text. The method names follow the shape agent
 * tooling already uses (initialize, tools/list, tools/call), but this is not
 * a claim of conformance with any particular protocol. */
#include "mediatoros/tools.h"

#include <string.h>

#define MEDIATOROS_VERSION "0.1.0"

enum {
    E_PARSE = -32700,
    E_INVALID_REQUEST = -32600,
    E_METHOD_NOT_FOUND = -32601,
    E_INVALID_PARAMS = -32602,
    E_TOOL_FAILED = -32000,
    E_DENIED = -32001,
    E_NEEDS_APPROVAL = -32002
};

static void put_id(an_sb *out, const an_json *id)
{
    if (id && (id->type == AN_J_STR || id->type == AN_J_NUM)) an_sb_json_value(out, id);
    else an_sb_puts(out, "null");
}

static void put_error(an_sb *out, const an_json *id, int code, const char *message)
{
    an_sb_puts(out, "{\"jsonrpc\":\"2.0\",\"id\":");
    put_id(out, id);
    an_sb_printf(out, ",\"error\":{\"code\":%d,\"message\":", code);
    an_sb_json_str(out, message);
    an_sb_puts(out, "}}");
}

static void put_result_open(an_sb *out, const an_json *id)
{
    an_sb_puts(out, "{\"jsonrpc\":\"2.0\",\"id\":");
    put_id(out, id);
    an_sb_puts(out, ",\"result\":");
}

void an_rpc_handle(an_rpc *r, const char *line, size_t len, an_sb *out)
{
    char perr[96];
    an_jdoc *doc = an_json_parse(line, len, perr, sizeof(perr));
    if (!doc) {
        an_sb msg;
        an_sb_init(&msg);
        an_sb_printf(&msg, "parse error: %s", perr);
        put_error(out, NULL, E_PARSE, msg.buf ? msg.buf : "parse error");
        an_sb_free(&msg);
        return;
    }
    const an_json *req = an_jdoc_root(doc);
    const an_json *id = an_json_get(req, "id");
    const char *version = an_json_str(an_json_get(req, "jsonrpc"), NULL);
    const char *method = an_json_str(an_json_get(req, "method"), NULL);
    const an_json *params = an_json_get(req, "params");
    int id_ok = !id || id->type == AN_J_STR || id->type == AN_J_NUM || id->type == AN_J_NULL;

    if (req->type != AN_J_OBJ || !version || strcmp(version, "2.0") != 0 || !method || !id_ok) {
        put_error(out, id_ok ? id : NULL, E_INVALID_REQUEST, "invalid request");
        an_jdoc_free(doc);
        return;
    }
    if (params && params->type != AN_J_OBJ) {
        if (id) put_error(out, id, E_INVALID_PARAMS, "params must be an object");
        an_jdoc_free(doc);
        return;
    }

    /* A request without an id is a notification: it runs, nothing is sent. */
    an_sb resp;
    an_sb_init(&resp);

    if (strcmp(method, "initialize") == 0) {
        put_result_open(&resp, id);
        an_sb_puts(&resp, "{\"server\":\"mediatoros\",\"version\":\"" MEDIATOROS_VERSION "\",\"agent\":");
        an_sb_json_str(&resp, r->tb->agent ? r->tb->agent : "");
        an_sb_puts(&resp, "}}");
    } else if (strcmp(method, "ping") == 0) {
        put_result_open(&resp, id);
        an_sb_puts(&resp, "{}}");
    } else if (strcmp(method, "tools/list") == 0) {
        put_result_open(&resp, id);
        an_sb_puts(&resp, "{\"tools\":");
        an_toolbox_list_json(r->tb, &resp);
        an_sb_puts(&resp, "}}");
    } else if (strcmp(method, "tools/call") == 0) {
        const char *name = an_json_str(an_json_get(params, "name"), NULL);
        const an_json *args = an_json_get(params, "arguments");
        if (!name) {
            put_error(&resp, id, E_INVALID_PARAMS, "tools/call needs a \"name\"");
        } else {
            char terr[256];
            an_sb result;
            an_sb_init(&result);
            an_call_status st = an_toolbox_call(r->tb, name, args, &result, terr, sizeof(terr));
            switch (st) {
            case AN_CALL_OK:
                put_result_open(&resp, id);
                an_sb_puts(&resp, "{\"content\":");
                an_sb_putn(&resp, result.buf ? result.buf : "null", result.buf ? result.len : 4);
                an_sb_puts(&resp, "}}");
                break;
            case AN_CALL_UNKNOWN_TOOL:
            case AN_CALL_BAD_ARGS:
                put_error(&resp, id, E_INVALID_PARAMS, terr);
                break;
            case AN_CALL_DENIED:
                put_error(&resp, id, E_DENIED, terr);
                break;
            case AN_CALL_NEEDS_APPROVAL:
                put_error(&resp, id, E_NEEDS_APPROVAL, terr);
                break;
            default:
                put_error(&resp, id, E_TOOL_FAILED, terr[0] ? terr : "tool failed");
                break;
            }
            an_sb_free(&result);
        }
    } else {
        put_error(&resp, id, E_METHOD_NOT_FOUND, "method not found");
    }

    if (id) {
        if (resp.oom || !resp.buf) put_error(out, id, E_TOOL_FAILED, "out of memory");
        else an_sb_putn(out, resp.buf, resp.len);
    }
    an_sb_free(&resp);
    an_jdoc_free(doc);
}
