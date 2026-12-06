# planmcp against the live services

Checked on 2026-12-06 (a Sunday, early morning in Kraków), planmcp
0.1.0 built with Zig 0.17.1 on Windows 11, with

    sh scripts/live.sh zig-out/bin/planmcp.exe     (or: zig build live)

One planmcp over MCP on stdio, every tool called on a trip around
Kraków with public places, 2 s between calls: about 30 requests to the
services per run. "Tomorrow" and "the next weekday" were both Monday
2026-12-07. The script ran three times; the table is the last run,
after the fixes below.

## Result

| Tool | Call | Worked | Bytes | What came back |
|---|---|---|---|---|
| find_place | Krakow Glowny, kind stop | yes | 1056 | pl-Polish-Trains_80416 first, tz Europe/Warsaw. Shown as "Krakow Glowny": Transitous's own name for the Polish stop is garbled in its ASCII index ("Kraków G?ówny"), so the plain name of a duplicate is shown (by design). Toruń and Gdańsk stations follow (Transitous's ranking). |
| find_place | Wawel, Kraków | yes | 542 | The hill and the castle, with region PL-12. |
| transit_trip | Kraków Główny to Wieliczka, tomorrow 09:00 | yes | 2458 | 3 trips from 09:08 (SKA1, bus 304, tram 7 then bus 304), all +01:00, walks to the town centre, a tight change marked, `later` given. |
| transit_trip | the same, arrive_by | yes | 2786 | 3 trips arriving 08:40 to 08:53, none after 09:00. |
| departures | Kraków Główny, now | yes | 2123 | 12 trains from now, track, operator, a 37 min delay with its planned time and two alerts. |
| travel_time | Wawel to Rynek Główny, walking | yes | 451 | 15 min, 1.1 km. |
| travel_matrix | Kraków Główny, Wawel, Rynek Główny, Plac Nowy | yes | 528 | 4 by 4, zero diagonal, 15 to 31 min. |
| sights | within 1500 m of Wawel, tomorrow 10:00 | yes | 4611 | 15 nearest of 355, all inside the castle hill. 2 open, 1 closed, 12 unknown: those 12 have no `opening_hours` in OpenStreetMap (checked in the raw answer), not a reading gap. |
| services | pharmacies near Kraków Główny, tomorrow 10:00 | yes | 2703 | 10 of 62, 8 with hours (all read), 2 untagged. |
| open_at | the cathedral's real hours (with month rules), tomorrow 10:00 at its lat,lon | yes | 517 | open until 17:00 +01:00, the winter rule applied. |
| open_at | a viewpoint's real hours (Jul 01-Oct 13 only) | yes | 453 | closed, no next opening within 7 days. |
| open_at | Mo-Fr 08:00-16:00; PH off, next weekday 10:00 | yes | 266 | open until 16:00. |
| open_at | Mo-Sa 10:00-18:00; PH off, Christmas Day 11:00 | yes | 315 | closed, Christmas Day named, opens again 2026-12-28 10:00 (the 26th is a holiday too). |
| guide | Kraków, see and do | yes | 6436 | Both sections, shortened to fit, 5 district articles named, CC BY-SA credit. |
| about | Wawel Castle | yes | 956 | The summary, its link and licence. |
| weather | Kraków, 3 days | yes | 962 | Today to Tuesday, sunrise 07:23 +01:00, snow amounts. |
| holidays | PL | yes | 509 | 60 days from today: 24, 25, 26 December, 1 and 6 January. |
| transit_trip | Krakow Glowny to Krakow Lobzow (no Polish letters), arrive by 08:30 next weekday | yes (after the fix) | 2088 | To Kraków Łobzów (pl-Polish-Trains_80374): SKA1 08:06, tram and bus, S34 08:25. |
| commute_check | Krakow Glowny to Krakow Lobzow, depart 08:25, line S34, next weekday | yes (after the fix) | 516 | no_live_data, planned on time, track and arrival given (tomorrow's train has no live data yet). |

Besides the run: all 102 distinct `opening_hours` values in the two
Overpass answers (sights and pharmacies) were read with open_at
against the recorded holidays, offline: 67 open, 35 closed, none
unknown; the closed ones were checked by eye.

## Fixed

- transit_trip, departures and commute_check took a wrong place for a
  name typed without Polish letters. Transitous doesn't read Ł as L:
  "Krakow Lobzow" finds no Łobzów at all, and planmcp planned to "Radio
  Kraków", a bus stop 1.5 km away, without a word. Now a match that
  lacks a word of the name is not taken as it is: Nominatim finds the
  place, Transitous is asked again with its local name near its point,
  and a stop within 400 m is used; where nothing fits, the call says
  so and names the match it refused (transit.zig, with tests).
- sights showed `"kind":"yes"` for buildings tagged historic=yes; now
  a later tag's value, else `historic` (places.zig).
- Addresses ignored `addr:place`, the place a house is numbered in
  when there is no street, so the cathedral's was "1, Kraków"; now
  "Zamek Wawel 1, Kraków", and a house number alone is left out
  (places.zig).

## Known, not fixed

- find_place kind stop for "Krakow Lobzow" still lists Transitous's
  matches as they are (no Łobzów among them); the names are shown, so
  the mismatch is visible. The service's limit.
- A stop found by its ASCII name is shown in ASCII ("Krakow Glowny"),
  also in commute_check's text.
- guide drops a listing's map-marker number at the start of a line,
  not inside one: one "4" stays in the see section.
- No failure was the service's in the last run.
