#!/usr/bin/env python3
"""A stand-in for deskmcp, for headrun's tests: an MCP stdio server with
deskmcp's tool shapes and nothing behind them.

Reads (desk_look, desk_find, desk_wait) never change anything. Acts
(desk_click, desk_type, desk_key) need `frame` to equal the current frame,
else they answer isError "stale look: ..."; on success the frame advances
(F1, F2, ...).

Environment:
  STANDIN_DESK_LOG=FILE        append each tools/call's params as one JSON line
  STANDIN_DESK_DIE_ON=TOOL     exit(1) after reading a call of TOOL, before answering
  STANDIN_DESK_SLOW_WAIT_S=N   desk_wait sleeps N seconds before answering
  STANDIN_DESK_SLOW_ON=TOOL    a call of TOOL sleeps STANDIN_DESK_SLOW_S seconds
                               (default 5) before it is answered
  STANDIN_DESK_REPORT_ENV=VAR  desk_look's text gets a line "env VAR: present"
                               or "env VAR: absent" (is VAR in this server's
                               environment)

Run as: python3 -I standin_desk.py
"""
import base64
import json
import os
import struct
import sys
import time
import zlib


def png_2x2():
    def chunk(kind, data):
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)

    rows = b"".join(b"\x00" + bytes([200, 30, 30, 30, 160, 30]) for _ in range(2))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 2, 2, 8, 2, 0, 0, 0)) \
        + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


PNG_B64 = base64.b64encode(png_2x2()).decode()

DESK = {"desk": {"type": "string"}}
ACT_COMMON = {
    "desk": {"type": "string"},
    "frame": {"type": "string"},
    "intent": {"type": "string"},
    "irreversible": {"type": "boolean"},
}


def tool(name, description, props, required, read):
    return {
        "name": name,
        "description": description,
        "inputSchema": {"type": "object", "properties": props, "required": required},
        "annotations": {"readOnlyHint": True} if read else {"destructiveHint": True},
    }


TOOLS = [
    tool("desk_look", "One picture of the desktop, with its frame.", DESK, ["desk"], True),
    tool("desk_find", "Things on the desktop whose name holds a text.",
         {**DESK, "text": {"type": "string"}}, ["desk", "text"], True),
    tool("desk_wait", "Wait until a named thing appears.",
         {**DESK, "text": {"type": "string"}, "timeout_s": {"type": "integer"}}, ["desk", "text"], True),
    tool("desk_click", "Click a thing on the desktop.",
         {**ACT_COMMON, "name": {"type": "string"}, "x": {"type": "integer"}, "y": {"type": "integer"}},
         ["desk", "frame", "intent"], False),
    tool("desk_type", "Type text where the keyboard is.",
         {**ACT_COMMON, "text": {"type": "string"}}, ["desk", "frame", "intent", "text"], False),
    tool("desk_key", "Press keys, each a chord.",
         {**ACT_COMMON, "keys": {"type": "string"}}, ["desk", "frame", "intent", "keys"], False),
]
ACTS = {"desk_click", "desk_type", "desk_key"}
LISTED_PER_PAGE = 4

frame = 1


def reply(msg_id, result=None, error=None):
    out = {"jsonrpc": "2.0", "id": msg_id}
    if error is not None:
        out["error"] = error
    else:
        out["result"] = result
    sys.stdout.write(json.dumps(out) + "\n")
    sys.stdout.flush()


def text_result(text, image=False, is_error=False):
    content = [{"type": "text", "text": text}]
    if image:
        content.append({"type": "image", "data": PNG_B64, "mimeType": "image/png"})
    return {"content": content, "isError": is_error}


def call(name, args):
    global frame
    if name == "desk_look":
        text = "frame: F%d" % frame
        var = os.environ.get("STANDIN_DESK_REPORT_ENV")
        if var:
            text += "\nenv %s: %s" % (var, "present" if var in os.environ else "absent")
        return text_result(text, image=True)
    if name == "desk_find":
        return text_result("1 match: button \"%s\" at 10,10" % args.get("text", ""))
    if name == "desk_wait":
        slow = os.environ.get("STANDIN_DESK_SLOW_WAIT_S")
        if slow:
            time.sleep(float(slow))
        return text_result("found: %s" % args.get("text", ""))
    if name in ACTS:
        current = "F%d" % frame
        if args.get("frame") != current:
            return text_result("stale look: frame %s is not the current frame %s; look again" % (args.get("frame"), current), is_error=True)
        frame += 1
        return text_result("frames: before %s after F%d" % (current, frame), image=True)
    return text_result("unknown tool: %s" % name, is_error=True)


def main():
    sys.stdout.reconfigure(newline="\n")  # "\n" only, also on Windows
    log = os.environ.get("STANDIN_DESK_LOG")
    die_on = os.environ.get("STANDIN_DESK_DIE_ON")
    slow_on = os.environ.get("STANDIN_DESK_SLOW_ON")
    slow_s = float(os.environ.get("STANDIN_DESK_SLOW_S", "5"))
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except ValueError:
            continue
        method = msg.get("method")
        msg_id = msg.get("id")
        if method == "initialize":
            reply(msg_id, {
                "protocolVersion": "2025-06-18",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "standin-desk", "version": "0"},
            })
        elif method == "tools/list":
            cursor = (msg.get("params") or {}).get("cursor")
            start = int(cursor) if cursor else 0
            page = TOOLS[start:start + LISTED_PER_PAGE]
            result = {"tools": page}
            if start + LISTED_PER_PAGE < len(TOOLS):
                result["nextCursor"] = str(start + LISTED_PER_PAGE)
            reply(msg_id, result)
        elif method == "tools/call":
            params = msg.get("params") or {}
            if log:
                with open(log, "a") as f:
                    f.write(json.dumps(params) + "\n")
            if die_on and params.get("name") == die_on:
                sys.exit(1)
            if slow_on and params.get("name") == slow_on:
                time.sleep(slow_s)
            reply(msg_id, call(params.get("name"), params.get("arguments") or {}))
        elif msg_id is not None:
            reply(msg_id, error={"code": -32601, "message": "method not found"})


if __name__ == "__main__":
    main()
