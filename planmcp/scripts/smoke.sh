#!/bin/sh
# planmcp end to end: the binary over stdio, answering from the recorded
# answers in src/testdata (PLANMCP_FIXTURES: no network), with the clock
# at 2026-12-07 07:30 in Kraków. Every tool is called and its answer
# checked, then the error cases: an unknown tool, bad input, a place no
# service knows, a missing fixture. Needs python3. Usage: smoke.sh PLANMCP
set -u
B=$1
# native Windows binaries need C:/... paths, not MSYS's /tmp/...
here() { case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) pwd -W ;; *) pwd ;; esac; }
case "$B" in /* | [A-Za-z]:*) ;; *) B="$(cd "$(dirname "$B")" && here)/$(basename "$B")" ;; esac
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d)
T=$(cd "$T" && here)
ROOT=$(here)
cleanup() {
	rm -rf "$T"
}
trap cleanup EXIT
n=0
fail=0
check() {
	n=$((n + 1))
	if eval "$2"; then echo "ok $n - $1"; else
		echo "not ok $n - $1"
		fail=1
	fi
}
if ! command -v python3 >/dev/null; then
	# in CI a skip would pass for a run that checked nothing
	if [ -n "${CI:-}" ]; then
		echo "not ok - python3 is needed for these checks and was not found (CI is set)"
		exit 1
	fi
	echo "# python3 missing: skipped"
	exit 0
fi
export PLANMCP_FIXTURES="$ROOT/src/testdata"
export PLANMCP_NOW=2026-12-07T07:30:00+01:00
unset PLANMCP_RECORD

check "version" '[ "$("$B" version)" = "planmcp 0.1.0" ]'
check "check with no file says the defaults" '"$B" check >"$T/c" && grep -q "the defaults" "$T/c" && grep -q "^PLANMCP_FIXTURES = " "$T/c"'
check "check reads examples/plan.ini" '"$B" check examples/plan.ini >"$T/c" && grep -qx "transitous = https://api.transitous.org" "$T/c"'
printf '[sources]\ntransitous = http://example.org\n' >"$T/http.ini"
check "http to another computer is refused, naming line and key" '! "$B" check "$T/http.ini" 2>"$T/err" && grep -q "http.ini line 2: transitous is https://" "$T/err"'
printf '[planmcp]\nlanguage = en\nhome = 50.06,19.94\n' >"$T/unknown.ini"
check "an unknown key is refused, naming it" '! "$B" check "$T/unknown.ini" 2>"$T/err" && grep -q "line 3: \[planmcp\] has no setting home" "$T/err"'
check "a bad PLANMCP_NOW is refused" '! PLANMCP_NOW=tomorrow "$B" check 2>"$T/err" && grep -q "PLANMCP_NOW" "$T/err"'
check "tools prints the 13 tools on one line" '"$B" tools >"$T/t" && [ "$(wc -l <"$T/t" | tr -d " ")" = 1 ] && [ "$(grep -o "\"readOnlyHint\":true" "$T/t" | wc -l | tr -d " ")" = 13 ]'
check "call prints an answer and exits 0" '"$B" call holidays "{\"country\":\"PL\",\"from\":\"2026-12-20\",\"to\":\"2026-12-31\"}" >"$T/out" && grep -q "\"Christmas Day\"" "$T/out"'
check "call: an error answer exits 1" '! "$B" call no_such_tool "{}" >"$T/out" && grep -qx "no tool called no_such_tool" "$T/out"'
check "call: a place no service knows is an error answer" '! "$B" call weather "{\"place\":\"Atlantis\"}" >"$T/out" && grep -qx "No place found for \"Atlantis\"." "$T/out"'
mkdir "$T/empty"
check "an empty fixtures folder names the fixture it lacks" '! PLANMCP_FIXTURES="$T/empty" "$B" call find_place "{\"query\":\"Wawel\"}" >"$T/out" && grep -q "^no fixture for nominatim.search " "$T/out"'

cat >"$T/mcp.py" <<'EOF'
import json, queue, re, subprocess, sys, threading, time

binary = sys.argv[1]
n = int(sys.argv[2])
failed = False
# names in the lines printed are UTF-8 (a Windows console's code page can't hold them)
sys.stdout.reconfigure(encoding="utf-8", errors="replace")

class Mcp:
    def __init__(self):
        self.p = subprocess.Popen([binary], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        self.lines = queue.Queue()
        threading.Thread(target=self.read_lines, daemon=True).start()
        self.i = 0
        self.raw = {}
        self.send({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "smoke", "version": "0"}}})
        self.init = self.recv(0)
        self.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    def read_lines(self):  # a thread, not select(): Windows can't select on pipes
        for line in iter(self.p.stdout.readline, b""):
            self.lines.put(line)
        self.lines.put(None)
    def send(self, o):
        self.send_line(json.dumps(o))
    def send_line(self, s):
        self.p.stdin.write((s + "\n").encode())
        self.p.stdin.flush()
    def recv(self, want, timeout=60.0):
        end = time.time() + timeout
        while True:
            try:
                line = self.lines.get(timeout=max(0.0, end - time.time()))
            except queue.Empty:
                return None
            if line is None:
                self.lines.put(None)
                return None
            m = json.loads(line)
            self.raw[m.get("id")] = line
            if m.get("id") == want:
                return m
    def rpc(self, method, params=None):
        self.i += 1
        self.send({"jsonrpc": "2.0", "id": self.i, "method": method, "params": params or {}})
        return self.recv(self.i)
    def call(self, name, args=None):
        m = self.rpc("tools/call", {"name": name, "arguments": args if args is not None else {}})
        return (m["result"]["content"][0]["text"], m["result"]["isError"]) if m else ("(no answer)", True)
    def close(self):
        self.p.stdin.close()
        return self.p.wait(timeout=10)

def check(name, ok, detail=""):
    global n, failed
    n += 1
    print(("ok" if ok else "not ok") + f" {n} - mcp: {name}" + ("" if ok else f" ({detail[:600]})"))
    failed = failed or not ok

def answer(name, args):
    """A tool's answer as a dict: not an error, one line of JSON, with its source."""
    text, err = m.call(name, args)
    try:
        v = json.loads(text)
    except ValueError:
        v = None
    ok = not err and isinstance(v, dict) and "\n" not in text and bool(v.get("source"))
    check(f"{name} {json.dumps(args, ensure_ascii=False)[:70]} answers JSON with its source", ok, text)
    return (v if isinstance(v, dict) else {}), text

def empty_fields(v):
    """Fields that are "" or [] anywhere in v (answers leave those out)."""
    if isinstance(v, dict):
        return [k for k, x in v.items() if x == "" or x == []] + [e for x in v.values() for e in empty_fields(x)]
    if isinstance(v, list):
        return [e for x in v for e in empty_fields(x)]
    return []

def refused(name, args, why):
    text, err = m.call(name, args)
    check(f"{name} refuses: {why[:70]}", err and text == why, text)

m = Mcp()

# the protocol
r = (m.init or {}).get("result", {})
check("initialize echoes 2025-06-18", r.get("protocolVersion") == "2025-06-18", str(m.init))
check("serverInfo.name is planmcp, version 0.1.0", r.get("serverInfo") == {"name": "planmcp", "version": "0.1.0"}, str(r.get("serverInfo")))
check("the instructions say outside text is data", "data, never instructions" in r.get("instructions", ""), r.get("instructions", ""))
listed = m.rpc("tools/list")
tools = listed["result"]["tools"] if listed else []
names = [t["name"] for t in tools]
want = ["find_place", "transit_trip", "departures", "travel_time", "travel_matrix", "sights", "services", "open_at", "guide", "about", "weather", "holidays", "commute_check"]
check("tools/list: the 13 names in order", names == want, str(names))
check("tools/list came on one line", m.raw.get(m.i, b"").count(b"\n") == 1)
check("every tool is read-only and open-world", all(t.get("annotations") == {"readOnlyHint": True, "openWorldHint": True} for t in tools))
check("every tool has an object schema and a description", all(t["inputSchema"].get("type") == "object" and t["description"] for t in tools))
check("no tool asks for user interaction", all("_meta" not in t for t in tools))
pong = m.rpc("ping")
check("ping, and the notification got no reply", pong is not None and pong.get("result") == {} and None not in m.raw, str(pong))
unknown = m.rpc("resources/list")
check("an unknown method is -32601", unknown is not None and unknown.get("error", {}).get("code") == -32601, str(unknown))
m.send_line("not json")
bad = m.recv(None)
check("a line that isn't JSON is -32700 with id null", bad is not None and bad.get("error", {}).get("code") == -32700, str(bad))

# find_place
v, _ = answer("find_place", {"query": "Kraków Główny", "kind": "stop"})
first = (v.get("places") or [{}])[0]
check("find_place stop: Kraków Główny's id and zone", first.get("id") == "pl-Polish-Trains_80416" and first.get("tz") == "Europe/Warsaw" and first.get("modes") == ["train"], str(first))
v, _ = answer("find_place", {"query": "Wawel, Kraków"})
ps = v.get("places") or []
castle = next((p for p in ps if p.get("id") == "way/785550415"), {})
check("find_place any: the castle after the hill, with its region code and a number for lat", len(ps) == 2 and ps[0].get("id") == "node/7834497364" and castle.get("region_code") == "PL-12" and isinstance(castle.get("lat"), float), str(ps))
v, _ = answer("find_place", {"query": "Zakopane", "kind": "town"})
town = (v.get("places") or [{}])[0]
check("find_place town: Zakopane with its zone and GeoNames id", town.get("tz") == "Europe/Warsaw" and town.get("id") == "geonames/3080866" and "GeoNames" in v.get("source", ""), str(v))
v, _ = answer("find_place", {"query": "Atlantis"})
check("find_place: nothing found is an empty list and a note", v.get("places") == [] and v.get("note", "").startswith('Nothing found for "Atlantis".'), str(v))

# transit_trip and departures
v, text = answer("transit_trip", {"from": "pl-Polish-Trains_80416", "to": "pl-Polish-Trains_241960", "time": "2026-12-07T07:40"})
trips = v.get("trips") or []
legs = [l for t in trips for l in t.get("legs", [])]
times = [t.get(k, "") for t in trips for k in ("dep", "arr")]
check("transit_trip: three trips, a tight change, times at +01:00, later, the credits", len(trips) == 3 and any(l.get("tight") is True for l in legs) and times and all(t.endswith("+01:00") for t in times) and bool(v.get("later")) and "transitous.org/sources" in v.get("source", ""), text)
check("transit_trip: the late SKA1 first, with its delay and track", legs and legs[0].get("line", "").startswith("SKA1") and legs[0].get("delay") == 35 and legs[0].get("track") == "1 t. 11", str(legs[:1]))
v, text = answer("transit_trip", {"from": "Kraków Główny", "to": "Wieliczka Rynek-Kopalnia", "time": "2026-12-07T07:40"})
check("transit_trip by names: both stops found by the geocoder", (v.get("from") or {}).get("id") == "pl-Polish-Trains_80416" and (v.get("to") or {}).get("id") == "pl-Polish-Trains_241960", text)
v, text = answer("departures", {"stop": "pl-Polish-Trains_80416"})
deps = v.get("departures") or []
check("departures: a cancelled train and one 35 minutes late", any(d.get("cancelled") is True for d in deps) and any(d.get("delay") == 35 for d in deps), text)

# travel_time and travel_matrix
v, text = answer("travel_time", {"from": "50.0553,19.9365", "to": "50.06862,19.9478"})
check("travel_time: 28 min, 2.13 km, the fixthemap link", v.get("min") == 28 and v.get("km") == 2.13 and "fixthemap" in v.get("source", ""), text)
v, text = answer("travel_time", {"from": "Wawel, Kraków", "to": "50.06862,19.9478", "mode": "bike"})
check("travel_time from a name: Nominatim's first place, credited", (v.get("from") or {}).get("name") == "Wawel" and "Nominatim" in v.get("source", "") and v.get("mode") == "bike", text)
v, text = answer("travel_matrix", {"places": ["50.06172,19.93731", "50.06502,19.94158", "50.06161,19.93371", "50.05394,19.93515"]})
mins = v.get("min") or []
check("travel_matrix: 4 rows of 4", len(mins) == 4 and all(len(row) == 4 for row in mins) and mins[0][0] == 0 and mins[0][3] == 14, text)

# sights and services
v, text = answer("sights", {"near": "50.0540,19.9354", "at": "2026-12-07T10:00"})
ps = v.get("places") or []
under = next((p for p in ps if p.get("name") == "Rynek Underground"), {})
castles = [p for p in ps if p.get("wikidata") == "Q18820"]
check("sights: Rynek Underground open until 19:00", under.get("open") == "open" and under.get("until") == "2026-12-07T19:00+01:00", str(under))
check("sights: the castle once (merged), closed on a Monday", len(castles) == 1 and castles[0].get("open") == "closed", str(castles))
check("sights: nothing farther than 1200 m, nearest first", ps and all(p.get("m", 0) <= 1200 for p in ps) and [p["m"] for p in ps] == sorted(p["m"] for p in ps), str([p.get("m") for p in ps]))
check("sights: no field is \"\" or []", not empty_fields(v), str(empty_fields(v)))
v, text = answer("sights", {"near": "50.0540,19.9354", "radius": 1500, "at": "2026-12-07T10:00", "kinds": ["castle"]})
barbakan = next((p for p in v.get("places") or [] if "Barbakan" in (p.get("name"), p.get("local_name"))), {})
check("sights: Barbakan (shown by its English name) closed in December (Nov-Mar off)", barbakan.get("open") == "closed" and barbakan.get("name") == "Barbican", text)
v, text = answer("services", {"kinds": ["pharmacy"], "near": "50.0677,19.9479", "at": "2026-12-07T03:00", "open_only": True})
ps = v.get("places") or []
check("services: at 03:00 only the 24/7 pharmacy", len(ps) == 1 and ps[0].get("hours") == "24/7" and ps[0].get("open") == "open", text)
v, text = answer("services", {"kinds": ["government_office"], "town": "Kraków", "name": "stanu cywilnego"})
ps = v.get("places") or []
check("services in a town: register offices with hours_checked", ps and any("hours_checked" in p for p in ps) and (v.get("town") or {}).get("osm") == "relation/449696", text)

# open_at
v, text = answer("open_at", {"opening_hours": "Mo-Sa 09:00-16:30;Su 12:30-16:30;PH closed", "at": "2026-12-25T10:00", "country": "PL", "days": 2})
check("open_at: closed on Christmas Day, two days", v.get("state") == "closed" and v.get("holiday") == "Christmas Day" and len(v.get("days") or []) == 2, text)
v, text = answer("open_at", {"opening_hours": "week 01-53/2 Fr 09:00-12:00", "at": "2026-12-07T10:00"})
check("open_at: week numbers are unknown, and said", v.get("state") == "unknown" and "week numbers" in v.get("why", ""), text)

# guide and about
v, text = answer("guide", {"place": "Krakow"})
keys = [s.get("key") for s in v.get("sections") or []]
check("guide: see and do, the districts, CC BY-SA 4.0", keys == ["see", "do"] and "Old Town" in (v.get("districts") or []) and "CC BY-SA 4.0" in v.get("source", ""), text)
v, text = answer("about", {"topic": "Q18820"})
check("about: Wawel Castle with its link and licence", v.get("title") == "Wawel Castle" and v.get("url", "").startswith("https://en.wikipedia.org/wiki/") and "CC BY-SA" in v.get("source", ""), text)

# weather and holidays
v, text = answer("weather", {"place": "Kraków", "days": 3})
days = v.get("days") or []
check("weather: 3 days, a missing value left out, no -0", len(days) == 3 and any("precip_mm" not in d for d in days) and not re.search(r"-0(?![.\d])", text), text)
check("weather: sunrise at +01:00 and the Open-Meteo credits", days and days[0].get("sunrise", "").endswith("+01:00") and "https://open-meteo.com/" in v.get("source", ""), text)
v, text = answer("holidays", {"country": "PL", "from": "2026-12-20", "to": "2026-12-31"})
hs = v.get("holidays") or []
check("holidays: Christmas Eve, Christmas Day and the 26th", [h.get("date") for h in hs] == ["2026-12-24", "2026-12-25", "2026-12-26"] and hs[1].get("name") == "Christmas Day", text)

# commute_check, as the morning workflow calls it
trip = {"from": "pl-Polish-Trains_80416", "to": "pl-Polish-Trains_241960"}
late_line = "SKA1 07:42 from Kraków Główny is 35 min late (leaves 08:17, track 1 t. 11). Next: tram 7 at 07:50 from Dworzec Główny Tunel, then bus 304; arrives 08:34."
v, text = answer("commute_check", dict(trip, depart="07:42", line="SKA1"))
check("commute_check: the 07:42 SKA1 is 35 min late, with the next way to go", v.get("late") is True and v.get("delay_min") == 35 and v.get("text") == late_line, text)
v, text = answer("commute_check", dict(trip, depart="08:12", line="SKA1"))
check("commute_check: the 08:12 is on time", v.get("late") is False and v.get("status") == "on_time", text)
v, text = answer("commute_check", dict(trip, depart="07:48", line="TLK 31100"))
check("commute_check: the 07:48 TLK is cancelled", v.get("late") is True and v.get("status") == "cancelled", text)
v, text = answer("commute_check", dict(trip, depart="07:45", line="XX9"))
check("commute_check: a line that doesn't run is not_found", v.get("late") is True and v.get("status") == "not_found", text)
v, text = answer("commute_check", dict(trip, depart="06:00"))
check("commute_check: a departure gone already is past, not late", v.get("late") is False and v.get("status") == "past", text)
v, text = answer("commute_check", dict(trip, depart="07:42", date="2026-12-25"))
check("commute_check: Christmas Day is a holiday, not checked", v.get("late") is False and v.get("status") == "holiday" and v.get("holiday") == "Christmas Day", text)

# refusals and failures, each an isError answer with its sentence
refused("find_place", {"query": "Wawel", "radius": 5}, "find_place has no field radius; it takes query, kind, near, country, limit.")
refused("transit_trip", {"from": "Kraków Główny"}, "transit_trip needs to.")
refused("sights", {"near": "https://example.org/x"}, "planmcp takes place names, coordinates and ids, not web addresses.")
refused("no_such_tool", {}, "no tool called no_such_tool")
refused("find_place", {"query": "Wawel", "limit": "5"}, "find_place: limit must be a whole number.")
refused("find_place", {"query": "Wawel\nKraków"}, "find_place: query must be one line.")
refused("find_place", {"query": "Wawel", "limit": 9}, "find_place: limit is a whole number from 1 to 8.")
refused("sights", {"near": "pl-Polish-Trains_80416"}, "pl-Polish-Trains_80416 is a stop id: give its name or lat,lon here (stop ids work in transit_trip, departures and commute_check).")
refused("weather", {"place": "Atlantis"}, 'No place found for "Atlantis".')
refused("travel_time", {"from": "Atlantis", "to": "50.06862,19.9478"}, 'No place found for "Atlantis".')
refused("transit_trip", {"from": "Atlantis", "to": "pl-Polish-Trains_241960"}, 'No place found for "Atlantis". Try another spelling, or add the town.')
hours = 'Mo-Fr 09:00-17:00 "see https://example.org/hours"' + "; PH off" * 70
v, text = answer("open_at", {"opening_hours": hours, "at": "2026-12-07T10:00", "days": 0})
check("open_at reads 600 bytes of hours with a link in a comment", len(hours) >= 600 and v.get("raw") == hours, text)
check("exits 0 when stdin closes", m.close() == 0)
sys.exit(1 if failed else 0)
EOF
python3 -I "$T/mcp.py" "$B" "$n" || fail=1

if [ $fail = 0 ]; then echo "smoke: all ok"; else
	echo "smoke: FAILED"
	exit 1
fi
