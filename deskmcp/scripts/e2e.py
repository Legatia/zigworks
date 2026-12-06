#!/usr/bin/env python3
"""Drives deskmcp over MCP on stdio through a list of tool calls, for runs
against real desktops (not part of `zig build test`).

usage: e2e.py DESKMCP DESKS.ini STEPS.json [PICTURES_DIR]

STEPS.json is a list of [tool, arguments, expect], where expect is "ok" or
"error" and arguments may hold "{frame}": the last frame deskmcp returned
(a look's, or the picture after an action), or "{frame0}": the one before
it. Each answer's text is printed; a picture is written to PICTURES_DIR.
Exit 1 when an answer is not what the step expects."""
import base64, json, os, re, subprocess, sys

exe, desks, steps_path = sys.argv[1:4]
pics = sys.argv[4] if len(sys.argv) > 4 else None
steps = json.load(open(steps_path))
p = subprocess.Popen([exe, desks], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
n = 0


def rpc(method, params):
    global n
    n += 1
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": n, "method": method, "params": params}) + "\n")
    p.stdin.flush()
    return json.loads(p.stdout.readline())


rpc("initialize", {"protocolVersion": "2025-06-18"})
tools = rpc("tools/list", {})["result"]["tools"]
print("tools:", " ".join(t["name"] for t in tools))
frames = []
bad = 0
for i, (tool, args, expect) in enumerate(steps, 1):
    s = json.dumps(args)
    if frames:
        s = s.replace("{frame}", frames[-1])
    if len(frames) > 1:
        s = s.replace("{frame0}", frames[-2])
    whole = rpc("tools/call", {"name": tool, "arguments": json.loads(s)})
    r = whole["result"]
    try:
        text = "".join(c.get("text", "") for c in r["content"])
    except TypeError:
        print("not text:", json.dumps(whole)[-1500:])
        raise
    for c in r["content"]:
        if c["type"] == "image" and pics:
            os.makedirs(pics, exist_ok=True)
            open(os.path.join(pics, "%02d-%s.png" % (i, tool)), "wb").write(base64.b64decode(c["data"]))
    m = re.search(r"(?:: frame|The picture after is frame) ([0-9a-f]{16})", text)
    if m:
        frames.append(m.group(1))
    got = "error" if r["isError"] else "ok"
    mark = "ok  " if got == expect else "BAD "
    if got != expect:
        bad += 1
    print("%s%2d %s %s -> %s: %s" % (mark, i, tool, s, got, text.replace("\n", " | ")[:700]))
p.stdin.close()
p.wait()
print("%d steps, %d not as expected" % (len(steps), bad))
sys.exit(1 if bad else 0)
