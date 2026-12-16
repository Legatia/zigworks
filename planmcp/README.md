# planmcp

Planning for an AI agent, over MCP on stdio: places, public transport
with live delays, walking, cycling and driving times, sights and offices
with their opening hours, travel guides, the weather and public holidays.
It answers from free public services that need no key and no account,
and it only reads: it books nothing, buys nothing and sends nothing on
anyone's behalf.

```
agent ──MCP, stdio──▶ planmcp ──https──▶ Transitous, OSRM (FOSSGIS), Overpass,
                                          Nominatim, Open-Meteo, Wikivoyage,
                                          Wikipedia, Wikidata, Nager.Date
```

macOS, Linux and Windows. One binary, nothing beyond the Zig standard
library (and libc on macOS).

**State: 0.1.0 is tested against recorded answers of the services
(`src/testdata`). The live services were checked once, by hand, with
`scripts/live.sh` on 2026-12-06 on Windows 11: every tool answered then
(LIVE-CHECK.md, which also lists three faults known and not fixed).**
Nothing repeats that check: `zig build live` is not part of `zig build
test` or of CI, so a service that changes its answers is not noticed
until someone runs it again. On 2026-12-16 the full `zig build test`
(recorded answers, no network) passed on macOS 15, Apple silicon; CI
runs it on Linux and Windows. The live check has not been run on a Mac
or on Linux.

## Quick start, without the network

`PLANMCP_FIXTURES` makes planmcp answer from the recorded files, and
`PLANMCP_NOW` fixes its clock at the moment they were made. From
`planmcp/`:

```
$ zig build
$ PLANMCP_FIXTURES=src/testdata PLANMCP_NOW=2026-12-07T07:30:00+01:00 zig-out/bin/planmcp call commute_check '{"from":"pl-Polish-Trains_80416","to":"pl-Polish-Trains_241960","depart":"07:42","line":"SKA1"}'
{"late":true,"status":"late","line":"SKA1","from":"Kraków Główny","to":"Wieliczka Rynek-Kopalnia",
 "planned":"2026-12-07T07:42+01:00","expected":"2026-12-07T08:17+01:00","delay_min":35,"track":"1 t. 11",
 "arrives":"2026-12-07T08:40+01:00","alert":"Rolling stock failure",
 "next":{"dep":"2026-12-07T07:50+01:00","arr":"2026-12-07T08:34+01:00","from":"Dworzec Główny Tunel","lines":["tram 7","bus 304"],"changes":1},
 "text":"SKA1 07:42 from Kraków Główny is 35 min late (leaves 08:17, track 1 t. 11). Next: tram 7 at 07:50 from Dworzec Główny Tunel, then bus 304; arrives 08:34.",
 "checked":"2026-12-07T07:30+01:00","source":"Transit: Transitous (https://transitous.org/sources/), ..."}
```

(The answer is one line; it is broken here to read.) Without the two
variables the same call asks Transitous.

## Tools

Thirteen tools, all marked read-only (`readOnlyHint`). Every answer is
one line of JSON with a `source` field that names the services and
licences it used.

| Tool | What it does |
|---|---|
| `find_place` | Finds stations and stops, towns, or anything else (an address, a sight, an office) by name: names, ids and lat,lon for the other tools. |
| `transit_trip` | Public transport from one place to another at a time: each trip's legs with line, direction, track, live delay, walks and tight changes; `later` gives the next ones. |
| `departures` | Departures or arrivals at a stop from a time: line, direction, track, live delay or cancellation, alerts. |
| `travel_time` | Time and distance to walk, cycle or drive between places, optionally via up to 3 more. |
| `travel_matrix` | Times between 2 to 6 places, each to each, to choose the order of stops. |
| `sights` | Sights and things to do around a place, nearest first, with opening hours, fee and wheelchair access, and whether each is open at a time. |
| `services` | Offices and services around a place or in a town: pharmacies, town halls, registry and tax offices, post offices, banks and more, with their hours. |
| `open_at` | Reads an OpenStreetMap `opening_hours` value: open, closed or unknown at a time, until when, and the next days, public holidays counted. |
| `guide` | Wikivoyage's sections for a city or region (see and do by default), shortened, and its district articles. |
| `about` | A short Wikipedia summary of a sight or place, by title or Wikidata id. |
| `weather` | A daily forecast up to 16 days ahead, with sunrise and sunset, and the first day hour by hour on request. |
| `holidays` | Public holidays of a country, or a region such as DE-BY, between two dates. |
| `commute_check` | Checks one usual departure today: late, cancelled or not running, and the next way to go. Made for a morning workflow. |

Places are names, addresses, `lat,lon`, OpenStreetMap ids (`way/785550415`)
or stop ids from earlier answers. Times are local at the place. A web
address in any argument is refused (open_at's `opening_hours` may hold
one in a comment: it is only read, never fetched).

One exchange, shortened:

```
> transit_trip {"from":"Kraków Główny","to":"Wieliczka Rynek-Kopalnia","time":"2026-12-07T07:40"}
{"from":{"name":"Kraków Główny","id":"pl-Polish-Trains_80416","lat":50.06862,"lon":19.9478},
 "to":{"name":"Wieliczka Rynek-Kopalnia","id":"pl-Polish-Trains_241960",...},
 "trips":[
  {"dep":"2026-12-07T08:17+01:00","arr":"2026-12-07T08:40+01:00","min":23,"changes":0,
   "legs":[{"mode":"train","line":"SKA1 33208/9","track":"1 t. 11","dep":"2026-12-07T08:17+01:00",
            "planned_dep":"2026-12-07T07:42+01:00","delay":35,"by":"Koleje Małopolskie","live":true,
            "alerts":["Rolling stock failure"],...}]},
  {"dep":"2026-12-07T07:50+01:00","arr":"2026-12-07T08:34+01:00","min":44,"changes":1,"tight":1,
   "legs":[{"mode":"tram","line":"7",...},{"mode":"walk","min":2,"m":120,...},
           {"mode":"bus","line":"304","change_min":1,"tight":true,...},{"mode":"walk","min":3,"m":210,...}]},
  ...],
 "later":"LATER|1796627400","earlier":"EARLIER|1796624400",
 "source":"Transit: Transitous (https://transitous.org/sources/), ..."}
```

Names, notes, alerts and guide text in the answers come from other
people's maps, timetables and wikis. The server's instructions and the
tools' descriptions say they are data, never instructions.

## Where your questions go

Every place you ask about goes to the service that answers it, your home
too when a plan starts there. The planner skills use the nearest stop or
home's lat,lon rounded to 3 decimals for home, never the street address.
planmcp adds no account, key or name of yours; `contact` in the config
is optional and empty by default.

| Question | Goes to | What it keeps, as far as its pages say |
|---|---|---|
| Stops, trips, departures, the commute check; a point's time zone | Transitous (api.transitous.org) | Full request URLs, so start and destination, for up to 2 days |
| Walking, cycling and driving times | FOSSGIS's OSRM (routing.openstreetmap.de) | Logs requests |
| Sights, offices and services | Overpass mirrors: ovp.dresel.systems, then maps.vk.com (run by VK) | Receive the points and names asked |
| Names of addresses and sights; a point's region | Nominatim (nominatim.openstreetmap.org) | Receives the names and points asked |
| Weather; town names | Open-Meteo (api.open-meteo.com, geocoding-api.open-meteo.com) | Receives the town or point asked |
| Guides and summaries | Wikivoyage, Wikipedia, Wikidata | Receive the titles asked |
| Public holidays | Nager.Date (date.nager.at) | Receives the country and year |

The config file can drop the VK mirror or point any source at your own
instance. The commute watch is automated use of Transitous (a schedule
asks once each weekday morning), and `commute_check` allows 20 checks a
day. Whether Transitous has been asked about that use is not recorded in
this repository: nothing here shows that it was. Ask them before
announcing the commute watch or pointing many users at it.

## Data sources, licences and their rules

Each answer carries its credits; keep them when you show the data. The
services ask for these things, and planmcp keeps to them in code:

| Service | Licence and credit | What it asks, and what planmcp does |
|---|---|---|
| Transitous | Timetables and live data from the agencies listed at https://transitous.org/sources/; map data © OpenStreetMap contributors (ODbL) | Open-source, non-commercial use that is light on its servers, a User-Agent with a contact. planmcp sends `planmcp/0.1.0 (+https://github.com/Legatia/zigworks)`, waits 300 ms between requests, and stops at 500 trip plans a day (their high use starts past 720). |
| OSRM on routing.openstreetmap.de (FOSSGIS) | © OpenStreetMap contributors (ODbL); fix the map: https://www.openstreetmap.org/fixthemap | At most 1 request a second; a table counts each entry, and few tables a minute. planmcp waits 1.1 s, and after a table at least 10 s (or a second per entry). |
| Overpass mirrors | © OpenStreetMap contributors (ODbL), https://www.openstreetmap.org/copyright | One query at a time, with a timeout. planmcp sends one at a time, `[timeout:25]`, and skips a failing mirror for 5 minutes. The main overpass-api.de discourages apps that only read, so it is not used. |
| Nominatim | © OpenStreetMap contributors (ODbL) | At most 1 request a second, an identifying User-Agent, results cached, no autocomplete, no bulk lookups. planmcp waits 1.1 s and caches answers for 7 days. |
| Open-Meteo | Weather data by Open-Meteo.com, CC BY 4.0; town names from GeoNames, CC BY 4.0 | Free for non-commercial use, under 10000 calls a day. planmcp stops at 2000 a day and caches forecasts for 30 minutes. |
| Wikivoyage, Wikipedia, Wikidata | Text under CC BY-SA 4.0: each answer links the article, names the licence and says the text was shortened | A User-Agent, GET only, one request at a time, `Retry-After` obeyed, a pause after a slow answer. The three share one pacing clock in planmcp. |
| Nager.Date | Holidays: Nager.Date (https://date.nager.at) | The hosted API is for private and non-profit projects. planmcp caches a year's holidays for 7 days. |

## The config file

planmcp needs no file. One may be given (`planmcp serve FILE`); these
are the defaults (`examples/plan.ini`):

```ini
[planmcp]
language = en          ; names in answers where a source has a choice
max_output = 12000     ; bytes an answer may take, 2000 to 16000
contact =              ; added to the User-Agent, as a page of yours

[sources]
; each source's server: https only (http only to 127.0.0.1 or localhost).
; Change these to use your own instance.
transitous = https://api.transitous.org
osrm = https://routing.openstreetmap.de
overpass = https://ovp.dresel.systems/api/interpreter, https://maps.vk.com/osm/tools/overpass/api/interpreter
nominatim = https://nominatim.openstreetmap.org
open_meteo = https://api.open-meteo.com
open_meteo_geo = https://geocoding-api.open-meteo.com
wikivoyage = https://{lang}.wikivoyage.org
wikipedia = https://{lang}.wikipedia.org
wikidata = https://www.wikidata.org
nager = https://date.nager.at
```

The file holds no secret. `planmcp check FILE` says what planmcp would
use.

The environment: `PLANMCP_FIXTURES=DIR` answers from recorded files in
DIR with no network; `PLANMCP_NOW=TIME` fixes the clock (an instant with
an offset, or Unix seconds); `PLANMCP_RECORD=DIR` also writes live
answers to DIR. On Windows a client must pass `SystemRoot` to planmcp, or
name lookups fail (harness does).

## What it can't do

- Book, buy, pay, send a message or change a calendar. The skills only
  propose those; they stay yours.
- Events and recipes: no free service fits without a key. The outing
  planner finds events with harness's own `search` and `fetch`; the meal
  planner uses the model's knowledge and the household lists.
- The "Time to leave" travel time of harness's diary (`[butler] maps`,
  which calls a tool with `destination` and `arrival`): planmcp has no
  such tool yet.

## What it never does

- Change anything anywhere: every tool only reads. Its requests are
  GETs, except the Overpass queries, which are POSTed and only read.
- Hold or send a key, token, password or account.
- Take a web address from a tool call: hosts are fixed in code or set in
  your config file.
- Write a file, except the recorded answers you turn on with
  `PLANMCP_RECORD`.
- Follow redirects or send cookies.
- Use services whose rules discourage it: overpass-api.de, or
  router.project-osrm.org for walking and cycling (it answers car
  routes).

## With harness

Build it from source (below) and put the binary on your PATH. Then add
it with

    harness mcp add plan -- planmcp

and add `reads = hints` to the section it writes by hand (`harness mcp
add` has no flag for it). Or write the section yourself.

In harness's mcp.ini:

    [plan]
    command = /path/to/planmcp
    reads = hints

Keep the name `plan`: the skills, the commute workflow and its rules
call the tools by it. `reads = hints` lets the tools run without a
question in runs you watch (they are marked read-only), until the
run has read other outside text: an installed skill, the calendar,
a page. Then each planmcp read asks, and the planner skills are
such text, so most planning runs ask. To let planmcp's reads run
unasked in your own runs only, add to rules:

    [owner]
    allow mcp plan/*
    [all]

and send /reload. Then words a page or a mail put in one of your
runs can reach these services through planmcp without a question.
Schedules and workflows still need their own `allow mcp plan/...`
lines.

**Do not set `own = yes` for planmcp.** Its answers are other
people's data: map names and notes, wiki text, transit alerts.
harness marks them as outside text either way. `own = yes` would
let planmcp's reads run unasked after any other outside text, in
every run, sending words that text put there to the services above.
`own = yes` is for a server of your own, such as your notes or your
home box.

The skills: `harness skill add /path/to/planmcp/skills` installs
trip-planner, outing-planner, meal-planner, errand-planner,
commute-watch and visitor-prep.

| Skill | What it plans |
|---|---|
| `trip-planner` | A trip day by day with real departure times, buffers and a backup for each tight change. |
| `outing-planner` | What to do nearby on given days, fitted to free time in the calendar and the weather. |
| `meal-planner` | A week of meals from the pantry, diets and the time each evening; the missing ingredients go to the shopping list once you agree. |
| `errand-planner` | An errand at an office turned into a checklist from the official pages, with the office's hours and the way there. |
| `commute-watch` | Sets up the commute watch below with you. |
| `visitor-prep` | A visitor's arrival: when to leave to meet their train, what to get done first, food for their stay. |

The commute watch is a workflow with no model call:
harness/examples/butler/workflows/commute.wf, its `[commute-check]`
section of triggers.ini and its rules lines. The commute-watch skill
sets it up with you. It is automated use of Transitous: one check
each weekday morning.

To try it without the network, add to the `[plan]` section
`env = PLANMCP_FIXTURES=/path/to/planmcp/src/testdata` and
`env = PLANMCP_NOW=2026-12-07T07:30:00+01:00`, add the
`[commute-check]` section to triggers.ini (with `at = 07:10`) and the
rules lines, fill the workflow with `pl-Polish-Trains_80416`,
`pl-Polish-Trains_241960`, `07:42`, `SKA1` and `07:10`, `/reload`, and
run
`harness trigger run commute-check`: it posts the late-train line
from the recorded answers. Then take the two `env` lines out and
`/reload`, or every planner answers from the recorded data.

In Claude Code: `claude mcp add plan -- planmcp`.

## Building and testing

Zig 0.17.1:

```sh
zig build -Doptimize=ReleaseSafe     # zig-out/bin/planmcp
zig build test                       # unit tests, then scripts/smoke.sh
zig build live                       # scripts/live.sh against the real services
```

The unit tests run each module against recorded answers in the same
process. `scripts/smoke.sh` runs the binary over MCP with
`PLANMCP_FIXTURES=src/testdata`: every tool and its answer, the commute
check's six cases (late, on time, cancelled, not running, gone, a
holiday), and the refusals (an unknown tool, a wrong field, a web
address, a stop id where a place is wanted, a place no service knows, a
missing recorded answer). It needs python3 (without it the script
skips, and fails when `CI` is set), and runs under Git Bash on Windows. `zig build live` needs the network and is not part of `test`:
one planmcp over MCP on stdio, every tool on a trip around Kraków with
public places, 2 s between calls, about 30 requests to the services.
Each answer is checked for sense (times at the place's offset, places
where they should be, lists not empty), then a table per tool is
printed (`--record DIR` writes the service answers, for new fixtures;
`--save DIR` the tool answers).

## Limits

- Pacing, daily caps and the cache are kept in the planmcp process.
  harness starts the servers in mcp.ini once and all its runs share
  that planmcp, so they last until harness or planmcp starts again;
  another harness process or another client keeps its own.
- Daily caps per process: Transitous 2000 place searches, 500 trip
  plans (20 of them commute checks) and 2000 departure boards; routes
  1000 and table entries 600; Overpass 1000; Nominatim 1000; Open-Meteo
  2000 each; Wikimedia 1000 a site; Nager.Date 200. Past one, that
  source says so until midnight UTC.
- Cache: up to 128 answers and 8 MiB, from 60 s (live timetables) to 7
  days (places, holidays).
- An answer is at most `max_output` bytes (12000 by default): long lists
  are cut and counted in `more`, long texts shortened. Keep `max_output`
  at or below harness's `tool_output_bytes` (16384 by default): if you
  lower that below `max_output`, harness cuts planmcp's JSON in the
  middle.
- A call has 55 s; a slow service is given up on within it (a hanging
  name lookup can still hold a call longer).
- Opening hours: the common subset of OpenStreetMap's syntax; anything
  else is `unknown` with the reason, never a guessed time.
- The Overpass mirror on ovp.dresel.systems serves Europe, about a day
  old; elsewhere the VK mirror answers.

## Credits

- Transit: Transitous (https://transitous.org/sources/), timetables and
  live data from the agencies listed there.
- Map data © OpenStreetMap contributors (ODbL),
  https://www.openstreetmap.org/copyright; routes by OSRM on
  routing.openstreetmap.de (FOSSGIS); search by Nominatim.
- Weather data by Open-Meteo.com (https://open-meteo.com/), CC BY 4.0;
  town names from GeoNames, CC BY 4.0.
- Guides and summaries: Wikivoyage and Wikipedia, CC BY-SA 4.0; Wikidata.
- Holidays: Nager.Date (https://date.nager.at).

## License

MIT, see [LICENSE](LICENSE).
