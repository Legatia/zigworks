#!/bin/sh
# planmcp against the real services, run by hand (zig build live; never by
# zig build test or CI). One planmcp over MCP on stdio, every tool called
# with a realistic trip around Kraków (public places only), 2 s between
# calls: about 30 requests to the services in all, well under their
# limits. Each answer is checked for sense (times at +01:00 in winter,
# places where they should be, lists not empty), then a table per tool.
# Needs the network and python3.
# Usage: live.sh PLANMCP [--record DIR] [--save DIR]
#   --record DIR  planmcp also writes each service answer to DIR (fixtures)
#   --save DIR    each tool answer is written to DIR as NN-tool.json
set -u
B=$1
shift
# Git Bash would rewrite arguments that start with / for Windows programs
export MSYS_NO_PATHCONV=1
unset PLANMCP_FIXTURES PLANMCP_NOW PLANMCP_RECORD
here() { case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) pwd -W ;; *) pwd ;; esac; }
case "$B" in /* | [A-Za-z]:*) ;; *) B="$(cd "$(dirname "$B")" && here)/$(basename "$B")" ;; esac
SAVE=
while [ $# -gt 0 ]; do
	case "$1" in
	--record | --save)
		if [ -z "${2:-}" ]; then
			echo "usage: live.sh PLANMCP [--record DIR] [--save DIR]" >&2
			exit 2
		fi
		mkdir -p "$2" || exit 1
		d=$(cd "$2" && here)
		if [ "$1" = --record ]; then
			PLANMCP_RECORD=$d
			export PLANMCP_RECORD
		else SAVE=$d; fi
		shift 2
		;;
	*)
		echo "usage: live.sh PLANMCP [--record DIR] [--save DIR]" >&2
		exit 2
		;;
	esac
done
cd "$(dirname "$0")/.." || exit 1
if ! command -v python3 >/dev/null; then
	echo "live: python3 missing"
	exit 1
fi
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
# python3 is a Windows program there, and the paths are not rewritten
T=$(cd "$T" && here)

cat >"$T/live.py" <<'EOF'
import datetime, json, math, queue, subprocess, sys, threading, time

binary, save = sys.argv[1], sys.argv[2]
sys.stdout.reconfigure(encoding="utf-8", errors="replace")

# Kraków's dates: tomorrow and the next weekday (Mon-Fri) after today
try:
    from zoneinfo import ZoneInfo
    today = datetime.datetime.now(ZoneInfo("Europe/Warsaw")).date()
except Exception:
    today = (datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(hours=1)).date()
tomorrow = today + datetime.timedelta(days=1)
weekday = tomorrow
while weekday.weekday() >= 5:
    weekday += datetime.timedelta(days=1)
T, W = tomorrow.isoformat(), weekday.isoformat()

class Mcp:
    def __init__(self):
        self.p = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.lines = queue.Queue()
        threading.Thread(target=self.read_lines, daemon=True).start()
        self.i = 0
        self.rpc("initialize", {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "live", "version": "0"}})
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    def read_lines(self):  # a thread: Windows can't select on pipes
        for line in iter(self.p.stdout.readline, b""):
            self.lines.put(line)
        self.lines.put(None)
    def send(self, o):
        self.p.stdin.write((json.dumps(o) + "\n").encode())
        self.p.stdin.flush()
    def rpc(self, method, params):
        self.i += 1
        self.send({"jsonrpc": "2.0", "id": self.i, "method": method, "params": params})
        end = time.time() + 70
        while True:
            try:
                line = self.lines.get(timeout=max(0.0, end - time.time()))
            except queue.Empty:
                return None
            if line is None:
                self.lines.put(None)
                return None
            m = json.loads(line)
            if m.get("id") == self.i:
                return m
    def close(self):
        self.p.stdin.close()
        return self.p.wait(timeout=10)

def km(a, b):
    """Distance in km between two (lat, lon)."""
    la1, lo1, la2, lo2 = map(math.radians, (a[0], a[1], b[0], b[1]))
    h = math.sin((la2 - la1) / 2) ** 2 + math.cos(la1) * math.cos(la2) * math.sin((lo2 - lo1) / 2) ** 2
    return 12742 * math.asin(math.sqrt(h))

def at(p):
    return (p.get("lat", 0.0), p.get("lon", 0.0))

def winter(times):
    """Times that are not at Kraków's winter offset."""
    return [t for t in times if t and not t.endswith("+01:00")]

STATION, WAWEL, RYNEK, WIELICZKA = (50.0677, 19.9479), (50.0540, 19.9354), (50.0617, 19.9373), (49.9833, 20.0560)
m = Mcp()
n = 0
calls = []  # (tool, ok, bytes, note)
first = True

def call(tool, args, judge):
    """One tool call; judge(answer dict) returns problems (empty: worked) and a digest."""
    global n, first
    if not first:
        time.sleep(2)
    first = False
    n += 1
    r = m.rpc("tools/call", {"name": tool, "arguments": args})
    text, err = (r["result"]["content"][0]["text"], r["result"]["isError"]) if r and "result" in r else (json.dumps(r), True)
    size = len(text.encode())
    if save:
        with open(f"{save}/{n:02d}-{tool}.json", "w", encoding="utf-8") as f:
            f.write(text + "\n")
    try:
        v = json.loads(text)
    except ValueError:
        v = None
    problems, digest = [], ""
    if err or not isinstance(v, dict):
        problems = ["error answer: " + text[:300]]
    else:
        if not v.get("source"):
            problems.append("no source")
        if "\n" in text:
            problems.append("more than one line")
        try:
            more, digest = judge(v)
            problems += more
        except Exception as e:
            problems.append(f"unexpected shape ({type(e).__name__}: {e})")
    ok = not problems
    print(("ok" if ok else "not ok") + f" {n} - {tool} {json.dumps(args, ensure_ascii=False)} ({size} bytes)")
    if digest:
        print("    " + digest)
    for p in problems:
        print("    problem: " + p)
    calls.append((tool, ok, size, "; ".join(problems)))
    return v if isinstance(v, dict) else {}

# find_place
def j_station(v):
    ps = v["places"]
    p = ps[0]
    bad = []
    if km(at(p), STATION) > 0.6: bad.append(f"first place {p.get('name')} is {km(at(p), STATION):.1f} km from the station")
    if p.get("tz") != "Europe/Warsaw": bad.append(f"tz {p.get('tz')}")
    if not p.get("id"): bad.append("no id")
    return bad, " | ".join(f"{q.get('name')} {q.get('id')} {q.get('modes')}" for q in ps[:3])
call("find_place", {"query": "Krakow Glowny", "kind": "stop"}, j_station)

def j_wawel(v):
    ps = v["places"]
    near = [p for p in ps if km(at(p), WAWEL) < 0.6]
    return ([] if near else ["no place within 600 m of Wawel"]), " | ".join(f"{p.get('name')} {p.get('id')} {p.get('kind', p.get('type', ''))}" for p in ps[:3])
call("find_place", {"query": "Wawel, Kraków"}, j_wawel)

# transit_trip, leaving at 09:00 and arriving by 09:00 tomorrow
def trips_digest(v):
    out = []
    for t in v["trips"]:
        lines = [l.get("line", "") for l in t.get("legs", []) if l.get("mode") != "walk"]
        out.append(f"{t['dep'][11:16]}-{t['arr'][11:16]} {t.get('changes')}ch {'/'.join(lines)}")
    return " | ".join(out)

def j_trip(arrive):
    def j(v):
        ts = v["trips"]
        bad = []
        if not ts: return ["no trips"], ""
        times = [t.get(k, "") for t in ts for k in ("dep", "arr")] + [l.get(k, "") for t in ts for l in t.get("legs", []) for k in ("dep", "arr")]
        if winter(times): bad.append(f"times not at +01:00: {winter(times)[:3]}")
        if any(t["dep"][:10] != T for t in ts): bad.append(f"a trip not on {T}")
        if arrive and any(t["arr"][11:16] > "09:00" for t in ts): bad.append("a trip arrives after 09:00")
        if not arrive and any(t["dep"][11:16] < "09:00" for t in ts if all(l.get("mode") != "walk" for l in t.get("legs", [])[:1])): bad.append("a trip leaves before 09:00")
        if km(at(v["from"]), STATION) > 0.8: bad.append(f"from is {v['from'].get('name')}, {km(at(v['from']), STATION):.1f} km from the station")
        if km(at(v["to"]), WIELICZKA) > 3: bad.append(f"to is {v['to'].get('name')}, {km(at(v['to']), WIELICZKA):.1f} km from Wieliczka")
        if not any(l.get("line") for t in ts for l in t.get("legs", [])): bad.append("no leg names its line")
        return bad, f"{v['from'].get('name')} -> {v['to'].get('name')}: " + trips_digest(v)
    return j
call("transit_trip", {"from": "Kraków Główny", "to": "Wieliczka", "time": f"{T}T09:00"}, j_trip(False))
call("transit_trip", {"from": "Kraków Główny", "to": "Wieliczka", "time": f"{T}T09:00", "arrive_by": True}, j_trip(True))

# departures now
def j_departures(v):
    ds = v["departures"]
    if not ds: return ["no departures"], ""
    times = [d.get("time", "") for d in ds] + [d.get("planned", "") for d in ds]
    bad = []
    if winter(times): bad.append(f"times not at +01:00: {winter(times)[:3]}")
    if not all(d.get("line") for d in ds): bad.append("a departure without its line")
    if not all(d.get("dir") for d in ds): bad.append("a departure without its direction")
    return bad, " | ".join(f"{d.get('time', '')[11:16]} {d.get('line')} > {d.get('dir')}{' +' + str(d['delay']) if d.get('delay') else ''}{' X' if d.get('cancelled') else ''}" for d in ds[:6])
call("departures", {"stop": "Kraków Główny"}, j_departures)

# walking: one route, and a table of four places last (the service allows few tables a minute)
def j_walk(v):
    bad = []
    if v.get("mode") != "walk": bad.append(f"mode {v.get('mode')}")
    if not 8 <= v["min"] <= 30: bad.append(f"{v['min']} min")
    if not 0.6 <= v["km"] <= 2.5: bad.append(f"{v['km']} km")
    if km(at(v["to"]), RYNEK) > 0.4: bad.append(f"to is {v['to'].get('name')}, {km(at(v['to']), RYNEK):.1f} km from the market square")
    return bad, f"{v['from'].get('name')} -> {v['to'].get('name')}: {v['min']} min, {v['km']} km"
call("travel_time", {"from": "Wawel, Kraków", "to": "Rynek Główny, Kraków"}, j_walk)

# sights within 1500 m of Wawel, open or not tomorrow at 10:00
def j_sights(v):
    ps = v["places"]
    if not ps: return ["no places"], ""
    bad = []
    if any(p.get("m", 0) > 1500 for p in ps): bad.append("a place farther than 1500 m")
    if [p.get("m") for p in ps] != sorted(p.get("m", 0) for p in ps): bad.append("not nearest first")
    states = [p.get("open") for p in ps]
    if any(s not in ("open", "closed", "unknown") for s in states): bad.append(f"open values {set(states)}")
    if winter([p.get("until", "") for p in ps]): bad.append("until not at +01:00")
    return bad, f"{len(ps)} places, more {v.get('more', 0)}; open {states.count('open')}, closed {states.count('closed')}, unknown {states.count('unknown')}: " + ", ".join(f"{p.get('name')} {p.get('m')}m {p.get('open')}" for p in ps[:6])
sights = call("sights", {"near": "Wawel, Kraków", "radius": 1500, "at": f"{T}T10:00"}, j_sights)

def j_services(v):
    ps = v["places"]
    if not ps: return ["no places"], ""
    return [], f"{len(ps)} places: " + ", ".join(f"{p.get('name')} {p.get('m')}m {p.get('open', '')}" for p in ps[:4])
call("services", {"kinds": ["pharmacy"], "near": "Kraków Główny", "at": f"{T}T10:00"}, j_services)

# open_at: two real values from the sights, then two whose answer is known
def j_open(want=None, holiday=False):
    def j(v):
        bad = []
        if v.get("state") not in ("open", "closed", "unknown"): bad.append(f"state {v.get('state')}")
        if want and v.get("state") != want: bad.append(f"state {v.get('state')}, wanted {want}")
        if holiday and not v.get("holiday"): bad.append("no holiday named")
        # local times without an offset, or at Kraków's winter offset
        if winter([t for t in (v.get("at", ""), v.get("until", "")) if len(t) > 16]): bad.append("times not at +01:00")
        return bad, f"{v.get('state')} until {v.get('until', '-')} {v.get('holiday', '')} {v.get('why', '')} days {json.dumps(v.get('days', []), ensure_ascii=False)[:160]}"
    return j
real = [p for p in sights.get("places", []) if p.get("hours")][:2]
for p in real:
    call("open_at", {"opening_hours": p["hours"], "at": f"{T}T10:00", "lat": p["lat"], "lon": p["lon"], "days": 2}, j_open())
call("open_at", {"opening_hours": "Mo-Fr 08:00-16:00; PH off", "at": f"{W}T10:00", "country": "PL"}, j_open("open"))
call("open_at", {"opening_hours": "Mo-Sa 10:00-18:00; PH off", "at": "2026-12-25T11:00", "country": "PL"}, j_open("closed", True))

# guide and about
def j_guide(v):
    ss = v["sections"]
    keys = [s.get("key") for s in ss]
    bad = [] if keys == ["see", "do"] else [f"sections {keys}"]
    if any(not s.get("text") for s in ss): bad.append("a section without text")
    return bad, f"{v.get('title')}: " + ", ".join(f"{s.get('key')} {len(s.get('text', ''))} bytes" for s in ss) + f"; districts {v.get('districts', [])}"
call("guide", {"place": "Kraków", "sections": ["see", "do"]}, j_guide)

def j_about(v):
    bad = [] if "Wawel" in v.get("title", "") else [f"title {v.get('title')}"]
    if len(v.get("extract", "")) < 100: bad.append("short extract")
    return bad, f"{v.get('title')} {v.get('url')} {len(v.get('extract', ''))} bytes"
call("about", {"topic": "Wawel Castle"}, j_about)

# weather and holidays
def j_weather(v):
    ds = v["days"]
    bad = []
    if len(ds) != 3: bad.append(f"{len(ds)} days")
    if ds and ds[0].get("date") != today.isoformat(): bad.append(f"first day {ds[0].get('date')}, not {today}")
    if winter([d.get(k, "") for d in ds for k in ("sunrise", "sunset")]): bad.append("sunrise or sunset not at +01:00")
    if any(not -35 < d.get(k, 0) < 30 for d in ds for k in ("min", "max") if k in d): bad.append("odd temperatures")
    if ds and not ("07:00" <= ds[0].get("sunrise", "")[11:16] <= "08:00"): bad.append(f"sunrise {ds[0].get('sunrise')}")
    return bad, f"{v.get('place', {}).get('name') if isinstance(v.get('place'), dict) else v.get('place')}: " + " | ".join(json.dumps(d, ensure_ascii=False)[:150] for d in ds)
call("weather", {"place": "Kraków", "days": 3}, j_weather)

def j_holidays(v):
    hs = v["holidays"]
    dates = [h.get("date") for h in hs]
    want = [d for d in ("2026-12-24", "2026-12-25", "2026-12-26", "2027-01-01", "2027-01-06") if today.isoformat() <= d <= v.get("to", "9")]
    missing = [d for d in want if d not in dates]
    return ([f"missing {missing}"] if missing else []), f"{v.get('from')}..{v.get('to')}: " + ", ".join(f"{h.get('date')} {h.get('name')}" for h in hs)
call("holidays", {"country": "PL"}, j_holidays)

# a made-up usual commute, typed without Polish letters: Krakow Glowny to
# Krakow Lobzow, there by 08:30 on the next weekday. The plan gives the
# usual train (the latest that leaves from the station itself), the check
# checks it by its line as a rider says it (SKA1, not SKA1 33314/5)
LOBZOW = (50.0820, 19.9171)
def j_commute_plan(v):
    ts = v["trips"]
    if not ts: return ["no trips"], ""
    bad = []
    if any(t["arr"][11:16] > "08:30" for t in ts): bad.append("a trip arrives after 08:30")
    if any(t["dep"][:10] != W for t in ts): bad.append(f"a trip not on {W}")
    if km(at(v["from"]), STATION) > 0.8: bad.append(f"from is {v['from'].get('name')}")
    if km(at(v["to"]), LOBZOW) > 0.8: bad.append(f"to is {v['to'].get('name')}, {km(at(v['to']), LOBZOW):.1f} km from Krakow Lobzow")
    return bad, f"{v['from'].get('name')} -> {v['to'].get('name')}: " + trips_digest(v)
plan = call("transit_trip", {"from": "Krakow Glowny", "to": "Krakow Lobzow", "time": f"{W}T08:30", "arrive_by": True}, j_commute_plan)
usual = None
for t in reversed(plan.get("trips", [])):
    legs = [l for l in t.get("legs", []) if l.get("mode") != "walk"]
    if legs and legs[0].get("from_id") == plan["from"].get("id"):
        usual = legs[0]
        break
if usual:
    depart = (usual.get("planned_dep") or usual["dep"])[11:16]
    line = usual.get("line", "").split(" ")[0]
    def j_commute(v):
        bad = []
        if not isinstance(v.get("late"), bool): bad.append("late is not true or false")
        if v.get("status") in ("not_found", "past", "holiday"): bad.append(f"status {v.get('status')}")
        if v.get("planned", "")[11:16] != depart: bad.append(f"planned {v.get('planned')}, not {depart}")
        return bad, f"{v.get('status')}: {v.get('text', '')}"
    call("commute_check", {"from": "Krakow Glowny", "to": "Krakow Lobzow", "depart": depart, "line": line, "date": W}, j_commute)
else:
    calls.append(("commute_check", False, 0, "no usual trip found to check"))
    print("not ok - commute_check: no usual trip found to check")

def j_matrix(v):
    mins = v["min"]
    bad = []
    if len(mins) != 4 or any(len(r) != 4 for r in mins): return [f"not 4 by 4: {mins}"], ""
    if any(mins[i][i] != 0 for i in range(4)): bad.append("the diagonal is not 0")
    if any(not (x is None or 0 <= x <= 60) for r in mins for x in r): bad.append("a walk over an hour")
    return bad, f"min {mins} km {v.get('km')}"
call("travel_matrix", {"places": ["Kraków Główny", "Wawel, Kraków", "Rynek Główny, Kraków", "Plac Nowy, Kraków"]}, j_matrix)

code = m.close()
print()
print("| Tool | Calls | Worked | Answer bytes | Problems |")
print("|---|---|---|---|---|")
for tool in dict.fromkeys(c[0] for c in calls):
    cs = [c for c in calls if c[0] == tool]
    print(f"| {tool} | {len(cs)} | {sum(c[1] for c in cs)} | {', '.join(str(c[2]) for c in cs)} | {' / '.join(c[3] for c in cs if c[3]) or '-'} |")
if code != 0:
    print(f"planmcp exited {code}")
sys.exit(0 if code == 0 and all(c[1] for c in calls) else 1)
EOF
if python3 -I "$T/live.py" "$B" "$SAVE"; then echo "live: all ok"; else
	echo "live: FAILED"
	exit 1
fi
