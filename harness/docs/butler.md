# The home butler

## Home butler

harness can look after a home run by Home Assistant (or Zigbee2MQTT),
through [homemcp](../../homemcp/), and a car on Smartcar, through
[carcloud](../../carcloud/). Setting it up takes a few commands in a terminal
and the rest in the chat; [TESTERS.md](../TESTERS.md) walks a tester through
it and their first week.

**State: experimental.** Everything on this page is tested against
stand-ins of Home Assistant, Smartcar, Tesla, a calendar and a mail
server. None of it has run in a real home yet: no real lock, valve,
alarm, doorbell or car. Don't let anything your safety depends on rest
on it, and keep the ordinary ways to do each thing.

```
harness init --butler      # or answer y to init's question: quiet hours on, 22:00-07:00
harness secret add ha      # Home Assistant's long-lived access token
harness run                # then, in the chat: /setup home
```

**`/setup home URL`** runs `homemcp discover URL` with the token (never
in the chat: a `/setup` message that looks like a token is refused and
logged as withheld) and shows home.ini as it would be written. Then one
message, a line each: the devices and rooms it found; what it will switch
when you ask (lights, plugs, heating, fans, speakers, scenes); what it
will ask you about every time (locks, valves, the garage, alarms, the
scenes that touch them); what it won't touch (cameras, smoke and CO
alarms); what it only watches (sensors); and the switches it
couldn't place, asked about every time until you sort them.
[Looks right] [Change it]. **Looks right** writes home.ini, mcp.ini's
`[home]` section (homemcp with the token as `HA_TOKEN`, `home_guarded` a
money tool: asked every time) and the home's lines
of `rules` (reading needs no question; your own requests switch what
home.ini allows), each shown in the chat first, then `/reload`. **Change
it** takes `/setup home leave NAME` (left out of home.ini), `/setup home
ask NAME` (asked every time) and `/setup home allow NAME` (a switch it
couldn't place, now a light or a plug; a lock, valve, alarm or opener
stays asked), then shows the message again. A sensor is never switched.
An answer writes only what its own message showed: a newer `/setup home`
closes the older message, and an answer to that one writes nothing. The
car, the calendar and the mailboxes alike. A `/setup home` still being read
when a newer one (or a change of its file) begins ends with "A newer /setup
home took its place."; the calendar's alike.

**`/setup car CLIENT_ID VEHICLE_ID USER_ID`**, after `harness secret add
smartcar` (the Smartcar application's client secret), shows car.ini: start
and stop charging and the charge limit (60–90 %), 10 commands a day, a
minute apart, no location, every command a line in
`state/car-actions.jsonl`; locking, unlocking and the rest are not in it.
`carcloud check` reads the car, and one message says what it answered and
what harness may do. [Looks right] writes car.ini, mcp.ini's `[car]` and
the car's lines of `rules` (reading it needs no question; your own
requests do what car.ini allows).

**`/setup routines`** (and right after Looks right) offers the butler's
routines one at a time, a sentence each with your devices, times and
temperatures in it, [Turn on] [Not now] [Show details]. Show details
shows the exact lines Turn on writes (the workflow file, its
`triggers.ini` section and its `rules` lines), then offers it again; no
rules syntax is shown unless you ask. Turn on writes them, marked
`added by /setup routines DATE`; a routine your home has nothing for
(no lock, no leak sensor, no car) is not offered. If its times or devices
changed since the offer, Turn on writes nothing and offers it as it is
now. They are workflows like
any other ([Workflows](triggers-and-workflows.md#workflows)): `/workflows` lists them, `/workflow rm NAME`
turns one off, and the files can be edited and `/reload`ed.

| Routine | Starts | What it does |
|---|---|---|
| Goodnight | you write or say "goodnight", or 15 minutes before quiet hours | the lights off, the heating to 18 °C, then one tap before the door is locked |
| Leaving | the last of you went out | one tap before locking; what is still open or on; one tap before the heating goes to 17 °C |
| Arriving | the first of you is back | the heating back to 21 °C, and a line |
| Morning summary | as quiet hours end | the house (the car, a calendar, the weather and the post when there are servers for them) in a few lines |
| Leak | a leak sensor reads water | at once, through quiet hours: [Close the water main] [Ignore]; with its fallback on, closed by harness when nobody answers in 5 minutes |
| Smoke alarm | a smoke or CO alarm goes off | at once, through quiet hours, on every speaker; nothing is acted on |
| Doors left open | a door or window opens | after 10 minutes, if it still is open, a line |
| Doorbell | a doorbell rings | at home "Someone's at the front door." (the parcel due today, when there is one); while away urgent; [Unlock the door] only for a lock you let unlock (The door, below) |
| Away | away mode coming on | one line and one tap for the heating; then doors urgent, the evening's lights, the 20:00 line, the heating back before you return (Away and travel, below) |
| Car for tomorrow | 90 minutes before quiet hours | a line when the car is low and not plugged in; one tap to start charging when it is |
| Warm the car | 30 minutes before a morning leave-by in your calendar, when the car reads below `[butler] warm_below` (5 °C) outside | "Warm the car for 8:10? It's -3 °C at the car." [Warm it] [Not today]; the tap turns the car's climate on, read back; offered for a car that warms (below) |
| Bills | your mailbox is on (Mail) | a line 3 days before a bill is due: who, how much, when |
| Deliveries | your mailbox is on | a line on the day a parcel comes |
| Flights, Invitations | your mailbox and a calendar are on | the time offered for the calendar, asked first |
| Trips | a calendar or your mailbox is on | trips from both (/trips), check-in, the airport's leave-by, the evening before (Away and travel, below) |
| Evening | at 21:00, or before quiet hours (`[evening-at]`, `/evening`) | one message about tomorrow: the first event and when to leave, the weather, the car, bills due (Health, habits and the evening, below) |

Nothing guarded runs without your tap: locks are only locked, valves and
garage doors only closed, alarms only armed (homemcp's home file allows
nothing else), each after an `approve` step's `yes` (The gate, under
Workflows), and no answer means nothing happens, but for one opt-in: the
leak's fallback (Emergencies, below), which closes the water main once
when nobody is on the alert in 5 minutes. The one way a door is ever
unlocked is the doorbell's [Unlock the door] (The door, below): your own
tap, for a lock you let unlock in home.ini yourself, never while you're
away. After the leak is turned on
with a valve, setup offers it: "If nobody answers the leak's question in
5 minutes, I close the water main myself, once, and tell you." [Turn on]
[Not now] [Show details], the line it adds shown on Show details. The files are in
[examples/butler](../examples/butler/), built into harness; where the setup
is, `/setup`. Where homemcp and carcloud are: `[butler] homemcp =` and
`carcloud =` in config.ini, else next to harness, else on PATH. After the
routines setup offers the evening message, the butler's manner (how
to address you, asked once; Health, habits and the evening, below) and
topics ([Topics](conversations.md#topics)). `/setup` alone says where each part is: the
home, the car, the calendar, mail, the routines, and a line each for
emergencies (who an unanswered urgent alert goes to; `/setup escalate`),
the evening message (on, and when) and the manner (the butler's and how
you are addressed, or plain).

### The diary

With [calmcp](../../calmcp/) (CalDAV: iCloud, Fastmail, Nextcloud, Google),
harness reads your calendar and changes it when you ask.

```
harness secret add caldav  # an app password (iCloud, Fastmail, Nextcloud); Google: an OAuth token
```

then in the chat **`/setup calendar ADDRESS USER`**, like `/setup calendar
https://caldav.fastmail.com you@fastmail.com` (iCloud:
`https://caldav.icloud.com`, Nextcloud: `https://HOST/remote.php/dav`). It
runs `calmcp discover` and shows calendar.ini as it would be written: every
calendar read, the server's calendar for new events the one that may
change. One message says which, and the next event. [Looks right] [Change
it]; `/setup calendar change NAME` and `/setup calendar read NAME` move a
calendar between the two. **Looks right** writes calendar.ini, mcp.ini's
`[calendar]` and the calendar's lines of `rules` (reading needs no
question), each shown first, then `/reload`. calmcp's changes to your own
events (`cal_create`, `cal_move`, `cal_cancel`) are asked by default like
any MCP tool: Allow 24 h, Always or an `allow mcp calendar/cal_create *`
line lets them run, and a trigger or workflow may use them where a line
of its section allows it. `cal_reply`, which answers others, is a money
tool there: asked every time, never granted, never given to helpers,
refused from schedules, triggers and workflows. (An mcp.ini that lists the
three under `money =`, as earlier setups wrote it, is read as above.)
An event with other attendees is moved or cancelled only when the call
says `notify_attendees: true`, and the calendar's server then tells them;
an Always or a rule for `cal_move` or `cal_cancel` covers such a call too.
With the morning summary on, it is offered again, to list today's
events.

- **The morning summary** lists today's events with their times, read with
  `cal_agenda`; its step is given no tool that changes the calendar.
- **Time to leave.** For an event with a place (not a call or a link), at
  its start less `[butler] travel` (30 minutes): "Time to leave for Dentist
  at 10:30: Dental clinic, ul. Długa 5, Kraków (about 30 min away)." With
  `[butler] maps = SERVER/TOOL`, a maps MCP server's travel time to that
  place, asked with `{"destination", "arrival"}`, instead.
- **Before a meeting.** 30 minutes before an event with people: when and
  where, who, what harness keeps of each (Birthdays, below: the relation
  and a birthday within two weeks, "Piotr Nowak (colleague): birthday
  30 November, in 6 days."), the last time each came up in your own
  conversations (long memory's search of the log; never members',
  schedules' or private turns), and the event's links.
- **Changes are asked.** For "move the dentist to Friday" the model reads
  the event and proposes the change; the question is the exact call (the
  event's id, its title and its start now, and the new start), which
  calmcp checks against the calendar before writing and reads back after.
  harness never accepts or declines an invitation on its own.

- **Warming the car.** With the warm-car routine on (setup offers it when
  the car server, `car`, has carcloud's `car_climate`, a Tesla, and a
  calendar is connected): 30 minutes before a leave-by before noon, harness
  reads the car once (`car_status` with `wake`: a sleeping Tesla is woken
  to read it, so on a Tesla carcloud does not declare the tool a read, and
  it runs unasked by the `allow mcp car/car_status *` line setup writes) and, below `[butler] warm_below` outside (5 °C; the car's own
  thermometer), asks "Warm the car for 8:10? It's -3 °C at the car."
  [Warm it] [Not today]. Only the tap makes the call, `car_climate
  {"state": "on"}` as the routine's file has it, and what the car reads
  back is said ("Climate on, set to 21 °C; inside 4 °C, outside -3 °C.").
  Not today, or no answer by the leave-by, sends nothing. Each leave-by is
  asked about once (`state/diary`); a warm morning, an afternoon, a car
  that can't be read: no question, a `warm car` line in the log. harness
  starts the routine itself (`harness:warm-car`, no triggers.ini section),
  so in quiet hours its question comes without a sound like any routine's.

The diary reads calmcp's `cal://upcoming` (today and tomorrow, as data)
every 10 minutes and after `/reload`. Its lines go to main at their
minute, through quiet hours (without a sound), once each:
`state/diary` keeps the ones said for two days, and each is a `diary` line
(kind `chat`) in the log. Its attendees are not added to the people you
deal with. Where calmcp is: `[butler] calmcp =`, else next to harness,
else on PATH.

**`harness doctor`** says, a line each, whether `harness run` runs, the
settings files read, the bot answers and you are paired, the model answers
(one short request), the home and the car answer (homemcp's and carcloud's
own `check`; these two lines come only for a home butler's folder: `harness
init --butler` was run, or one of the two is connected), a trigger is paused or failing, voice notes have their key,
and the quiet hours; each that doesn't work says what to do, like "Bot: no
bot token stored. Store the one @BotFather gave you: harness secret add
telegram". It takes no lock, so it works while harness runs. One line,
"Your rules", is `harness audit`'s count: how many of the hostile calls it
tries would run without asking with your settings as they are. Wide lines
are yours to write, so it never counts as a piece that doesn't work.
`Snapshots` comes only while harness can't read one of the kept snapshots or a
folder of them, and names it: no kept copy is deleted until it can.
`Computer` gives the computer's disks, memory and Wi-Fi signal, and
`Sleep` when it goes to sleep by itself ([This computer](computer.md)).

**`harness report`** writes one file for a bug report,
`harness-report-YYYYMMDD-HHMMSS.txt` in the folder you run it from (else
the data folder): the version, the data folder's path, doctor's lines,
the settings files whole (logins.ini, home.ini, car.ini and the workflows
too), `state/status` and the log's last 200 lines. Every stored secret
the settings name (and, with the file store, every one stored) is masked
as `[secret:NAME]`; what looks like a bot token or a password in an
address is taken out. The log holds what you and harness said in
conversations that are not private, and the settings hold what you wrote
in them (numbers, addresses, names, a medicine's name): read it before
you send it. [TESTERS.md](../TESTERS.md#sending-a-report) lists all it
holds and leaves out.

### Away and travel

With the **Away** routine on (`/setup routines` offers it), harness knows
when the house is empty and acts like it:

```
20:41  Butler:  Away mode is on: everyone has been out since 08:41. Doors, windows
                and movement come to you at once, and the living room light goes on
                and off in the evening. Heating to 17 °C while you're away?
                                                   [Heating to 17 °C] [Leave it]
02:10  Butler:  The back door opened while you're away.          [I'm on it]
20:00  Butler:  All quiet at home. The front door bell rang at 14:10, probably the DHL parcel.
16:15  Butler:  The heating is going back to 21 °C for your return at about 18:15.
```

- **On** when everyone has been out `[butler] away_after` (12h; from
  homemcp's `home://presence`, so the home file's `[people]` should list
  everyone who lives there), when a trip is under way and nobody is home
  (Trips, below), or by **`/away on`** or **`/away until DAY [HH:MM]`**
  (tomorrow, sun, 29 nov; back at 18:00 unless you say). **Off** when the
  first of you is back, by `/away off`, or, with no `[people]`, when the
  return you gave (or the trip's) has come. After `/away off` (a house
  sitter staying) it comes on by itself only for a later leaving or trip.
  `/away` says how it stands.
- **The heating**, asked once as it comes on, only when it is set above
  `[butler] away_temp` (17 °C); two hours before you're back (a trip's last
  arrival plus `[butler] travel`, or `/away until`'s time), and when it
  goes off unless the Arriving routine does it, back to `[butler]
  home_temp` (21 °C), but only when it is at the away temperature or below.
- **Lights that make it look lived in**: those `rules` lets
  `harness:away` switch (the routine writes two, a living room's first;
  `/away lights NAME, NAME` or `/away lights none` changes them, and takes
  only home.ini's lights that aren't guarded). On from 19:00 and off from
  22:30, each up to 30 minutes later, at a minute of their own every
  evening; nothing is said of them.
- **Any door, window or movement is urgent**: a trigger per sensor
  (`while = away`), through quiet hours, to the household as `[butler]
  escalate` says, and said on the speakers ("The back door opened. The
  owner has been told.").
- **One line at 20:00**: "All quiet at home." when no door, window or
  movement came since the last one, else what did and when; then each
  ring at the door and each parcel the deliveries saw delivered ("A
  parcel was left at 14:10.", Errands and upkeep).
- **What it may do by itself**: `home_set` alone, through the gate as
  `harness:away` with nobody to ask (a rule must allow each call:
  `[harness:away]` in rules, these calls exactly); never `home_guarded`,
  never a lock, a valve, the garage or an alarm.
- **State.** `state/away` (on or off, why, since, until, the lights'
  seed and evening, what happened since the last 20:00 line), written
  whole; log lines `away on`, `away off`, `away summary`, and each call's
  gate and tool lines.

With the **Trips** routine on (offered with a calendar or your mailbox),
flights, trains and hotel stays become trips in `state/trips/` (a file
each), from the calendar (the diary's today and tomorrow: a trip only in
the calendar is known a day ahead) and from travel mail (each mail
mailmcp marks travel is read once, by the model, as data; its text is
never logged). **`/trips`** lists them, times in each place's own time
where the mail gave it:

```
Lisbon, Fri 4 Dec – Mon 7 Dec:
Fri 4 Dec 07:15 LO 3921 Kraków → Lisbon, arrives 10:40 Lisbon time
Mon 7 Dec 11:30 Lisbon time LO 3922 Lisbon → Kraków, arrives 17:45
```

- **Check-in**, 24 hours before a flight, once: "Check-in for LO 3921
  Kraków → Lisbon (tomorrow 07:15) is open: https://www.lot.com/…"; the
  mail's link only when it is the airline's own (https, its domain), else
  "on LOT's site or app".
- **Time to leave for the airport**: the diary's line, for a flight
  `[butler] airport` (2h) earlier still: "Time to leave for the airport:
  Flight LO 3921 Kraków – Lisbon at 07:15, from Kraków (KRK); be there by
  05:15 (about 30 min away)."
- **The evening before** (19:00, or 15 minutes before quiet hours when
  they start earlier): one line from `trips.wf`: when to leave, the
  weather there (with search set: an agent step, the trip's values as
  data) and what to pack for its length (and its weather).
- **No flight status.** Ask "is LO 3921 on time?" and the model reads the
  airline's page, as it reads any page (a recipe of the errands skill,
  Errands and upkeep). Nothing follows a flight's status by itself.
- **From before.** Earlier versions followed a flight's status through
  `[butler] flight_status = SERVER/TOOL`, a flight-status MCP server's
  tool. No such server exists, so it never ran against a real one, and it
  is gone. The key is read past and named at start and at `/reload` as no
  longer used (whatever its value); the statuses kept in
  `state/trips/state.json` stay there, unread.

### The door

homemcp's doorbells (Home Assistant's doorbell events and binary sensors,
a Zigbee2MQTT button named a doorbell) push `ring`. The **Doorbell**
routine:

- while someone is home: "Someone's at the front door, probably the DHL
  parcel." (the parcel the deliveries expect: out for delivery or due
  today, from your messages and your mailbox (Errands and upkeep); only a
  carrier's name from their table, never a mail's or a sender's words),
  said on every speaker when the home has one; in quiet hours without a
  sound as any routine's line;
- while you're away: "Someone's at the front door while you're away.",
  urgent, through quiet hours and to the household, noted for the 20:00
  line, and never with a button that unlocks;
- **[Unlock the door]** only when home.ini lets the lock unlock (setup
  never writes that: add `unlock` to its `allow` line by hand), and only
  on the line while someone is home: the tap is your own request, that one
  call, asked as every guarded call is; no answer in 10 minutes, nothing
  happens. Nothing unlocks by itself, members get no such button, and no
  camera is ever used.

## Emergencies

An urgent alert, the first message of an urgent trigger or workflow (the
leak's question, the smoke alarm's line), is answered when you tap any of
its buttons or reply to it. A post that would otherwise have none gets
one: [I'm on it]. Until then it goes to the people of your household you
name, in turn:

```ini
[butler]
escalate = 5m anna, 15m piotr      ; members ([Household](household.md)), each told when nobody is on it yet
```

```
03:12  Butler, to you:   Water leak: Sink leak, Kitchen.   [Close the water main] [Ignore]
03:17  Butler, to Anna:  Nobody has answered this yet: Water leak: Sink leak, Kitchen.   [I'm on it]
03:19  Anna:             (taps I'm on it)
       Butler, to you:   Anna is on it: Water leak: Sink leak, Kitchen.
```

- **Setting it in the chat.** `/setup escalate 5m anna, 15m piotr` shows
  the line and asks once, [Turn on] [Not now]; Turn on writes it to
  config.ini (as `harness config set` writes a setting) and reloads.
  Only members can be named: a name `/members` doesn't list is refused,
  and one whose code still waits is taken with a note that they are told
  once they joined. `/setup escalate off` asks the same way; `/setup
  escalate` alone says who is told now. It works in the desk's chat too.
  `/setup` alone has a line for it: "Emergencies: an urgent alert you
  don't answer goes to Anna after 5 minutes, then Piotr after 15
  minutes."
- **Who.** `[butler] escalate` is for every urgent trigger and workflow; a
  trigger's `escalate = …` or a workflow's head line `escalate …` replaces
  it, and `escalate = no` keeps that one to you. Only urgent ones escalate
  (`escalate` without `urgent` is a bad line), so an urgent alert that
  isn't about the home (a server down) says `escalate = no` if your
  household shouldn't read it. Up to 5 steps, from 1 minute to 24 hours
  after the alert, each later than the one before.
- **Your own phone.** A step may be `call` where a member's name would
  be: `escalate = 3m call, 10m anna` rings your own phone after 3
  minutes, reads the alert out, and takes your yes or no
  ([Your phone](phone.md); it needs `[phone]` and a Twilio account, and
  is off without them).
- **What they get.** The alert's first line in their own chat with the bot,
  and [I'm on it]: never its buttons. Members approve nothing; their "I'm
  on it" answers it for everyone (no one else is told, nothing is made by
  harness), the others' messages say who has it, and you are told. A
  member who can't be reached (not joined, or never wrote to the bot) is
  said to you, and the next one is told all the same.
- **The speakers.** When the alert's trigger has `announce` (or the trigger
  that started its workflow does), the house says it again at each step.
  `speakers = all` on a trigger says its `announce` on every speaker, not
  only in the event's room; `speakers = here` says it on this computer,
  where an urgent line goes before any other.
- **The fallback.** An urgent workflow's `approve` step with `yes` may say
  `fallback 5m`: nobody on it by then, harness taps its yes itself, once.
  The next step must be homemcp's `home_guarded` locking, closing or
  arming (`lock`, `close`, `arm_home`, `arm_away`), fixed in the file as
  `yes` asks; anything else is a bad line when the file is read, and it
  can't come later than the question's `timeout`. The call is the gate's
  like any (a deny rule or `/dryrun` stops it), logged "made by harness: no
  one answered in time"; the question says "Close the water main (no one
  answered: harness did it), 03:17"; the routine's next line begins "No
  one answered in 5 minutes:" ("No one answered in 5 minutes: Water main
  closed (it reports closed)."). It doesn't stop the escalation.
- **State.** `state/alerts` keeps each alert (masked), who was told and
  how it ended, written whole as it changes, so escalation goes on after a
  restart and [I'm on it] still works; an alert is dropped a day after it
  began. The log's kind `alert`: `open`, `escalated`, `announced`,
  `acknowledged`, `closed` and `absence` (the fallback: the alert, its
  time, when harness acted, and the call).

## Health, habits and the evening

**Medication reminders** (reminders only: no advice).

```
/med add Metformin at 08:00, 20:00
```

Each medication is a workflow harness writes for you:
`workflows/med-1.wf` (numbered, never named after the medicine), filled in
from `examples/butler/workflows/medicine.wf`, and a schedule per time in
`triggers.ini`:

```ini
; added by /med 2026-12-06: med-1 at 08:00
[med-1-0800]
at = 08:00
late = 3h
start = workflow med-1 08:00
```

Both are read as harness reads them before anything is written, then
applied at once (no `/reload`). At each time the workflow's remind step
(Workflows, Reminders) puts "Time for Metformin (08:00)." in your chat
with the bot, with [Taken]; not taken 30 minutes later, the same line
once more; tap **Taken** (or reply "taken" to either) and both say
"Taken, 08:05". They ring at their minute, in quiet hours too (`ring
yes`): you set that minute. Not taken in 12 hours, the reminder closes
("No answer in time."). A time already past when you set it starts the
next day; one harness couldn't start within 3 hours (it wasn't running)
is skipped that day. Those 3 hours go on past midnight: a 23:30
reminder still comes at 00:15 when harness starts then.

- `/med tell Metformin anna` (asked for per medication): not taken an hour
  after its reminder, Anna ([Household](household.md)) reads in her own chat "The
  owner hasn't marked a medicine as taken. (The reminder went at 08:00.)"
  (a fixed line and the time, never the medicine's name), and you read "I
  told Anna that the 08:00 reminder isn't marked done."; a tap afterwards
  tells her "It's marked done now (the 08:00 reminder)." `/med tell
  Metformin off` stops it.
- `/meds` lists them from the first line `/med` writes in each file ("#
  added by /med 2026-12-06: Metformin at 08:00 and 20:00; tell anna"):
  "Metformin: 08:00, 20:00. Anna hears if one isn't taken in an hour." A
  file changed by hand is listed as "med-3: changed by hand (/workflow
  med-3)." `/med rm NAME` removes its workflow as `/workflow rm` does (a
  reminder still open is withdrawn) and its schedules; `/med add` again
  with the same name sets other times, keeping its number and who hears.
  Each time `/med` writes a file again, the text it replaces is kept in
  `state/workflows/med-N/versions/` (the last 10), and a reply says so
  when that text had been changed by hand. `/trigger rm med-1-0800` is
  refused: a schedule a workflow starts from goes with that workflow
  (`/med add` with other times, or `/med rm`). At most 20. Members can't
  use them; the `household` tool's `meds_add` and `meds_remove` are asked
  every time, whatever the rules.
- **What is kept:** the workflow and its `triggers.ini` sections, each
  reminder's instance in `state/workflows/med-N/`, and its inbox item. The
  log never names a medication: the line of `/med` or `/meds` keeps its
  first word ("add (withheld)"), the `med` lines (kind `config`) carry a count, the workflow
  and its schedules are `med-N`, and `private yes` keeps the reminder's text
  out of the log and the journal (the inbox keeps it only while the
  reminder is open). A message of yours that names one is logged as any
  message is, with the `household` tool's answer to it. No health data
  from devices is read.
- **From before.** Earlier versions kept medications in `state/meds` and
  reminded by code of their own. At the first start of `harness run` after
  the update, each is written as `/med add` would (its member kept), a
  reminder that already went today is not sent again at its time, the
  file is kept as `state/meds.migrated`, and main hears once, naming no
  medicine: "Your 2 medication reminders are workflows now (/meds lists
  them). A reminder sent before this update no longer answers its Taken
  button; one not yet taken comes once more." (In quiet hours that line
  comes without a sound; when it doesn't get through, it is kept and sent
  again.) The reminder not yet taken comes right away,
  if it went less than 12 hours ago, with a Taken that works; its repeat
  and its member's message count from then. If the move fails, harness
  says why, keeps `state/meds`, and tries again at the next start.

**Bedtime** (off until set): `/bedtime 23:30` (or `[butler] bedtime =
23:30`; `/bedtime off`). From then until quiet hours end (06:00 without
them), your first message of the night, in any of your chats, gets one
line: "It's past half eleven." Once a night (`state/bedtime`); commands
and taps don't count.

What `/bedtime`, `/evening` or an answer to `/setup` writes into the
settings files is applied at once. While a run goes on it can't be, and the
answer says so: "Bedtime 23:30 is written; it applies after /reload, when
nothing is running." `/bedtime` and `/evening` alone say it until then.

**Habits.** Once a week (from 10:00, a week after the last look) harness
reads the log for what you asked the home to do: homemcp's `home_set`
calls of your own runs that worked, in the last 14 days. Your household's,
the house's speakers', schedules', routines' and private conversations'
(the log keeps only their sizes) never count. The same call (device,
action, value) within 20 minutes on at least 4 of those days is one
suggestion:

```
Butler:  You switch the coffee machine on at about 6:45 on weekdays. Shall I do that?
                                            [Yes] [No, and don't ask again]
```

- Never a guarded device: only lights, plugs, switches, heating, blinds,
  fans, scenes and speakers home.ini lets act, with that action (never a
  lock, an alarm, a valve, the garage, or a switch setup couldn't place),
  and checked again when you tap Yes.
- At most one a week. It is a schedule's question: without a sound in
  quiet hours, and it waits 7 days. No is for good; unanswered, it may
  come again after 4 weeks; nothing is set up without your Yes.
- **Yes** shows the routine's three parts, then writes them:
  `workflows/habit-coffee-machine-on.wf` (that one call; a line only when
  the device doesn't confirm), its schedule in `triggers.ini` (`at =
  06:45`, `days = mon, tue, wed, thu, fri`; weekends, or every day, as you
  did it) and the rules line allowing exactly that call for that step
  (`[workflow:habit-coffee-machine-on/act]`). `/workflow rm
  habit-coffee-machine-on` stops it.
- `state/habits`: the last look's day, and each suggestion (device,
  action, value, time, days) with your answer.

**The evening** (off until set; `/setup routines` offers it after the
routines, at 21:00, or 30 minutes before quiet hours that start earlier):
one message about tomorrow, each line only when it has something, none at
all when nothing has:

```
21:00
Butler:  Tomorrow: Dentist at 10:30 (Dental clinic, ul. Długa 5, Kraków); leave by 10:00.
         Weather in Kraków tomorrow: 3 °C, rain after 14:00.
         Car 34 %, 150 km, plugged in.
         Bill due tomorrow: Energa Obrót, 249.99 PLN.
```

- It is a workflow, like the morning summary: Turn on writes
  `workflows/evening.wf` (harness/examples/butler/workflows/evening.wf
  with what you have filled in) and its schedule in `triggers.ini`:
  `[evening-at]`, `at = 21:00`, `late = 2h` (more than 2 hours late,
  harness wasn't running, that evening's is skipped). `/workflow evening`
  shows it; changed by hand, it stays as you wrote it until the next
  `/evening HH:MM`. Something to read connected later (`/setup car`,
  `/setup calendar`, `/setup mail mine`, the morning summary's town)
  writes it again with that, at the same time (the text it replaces kept
  in `state/workflows/evening/versions/`); one you changed by hand stays,
  and main says so.
- Its step `read` is an agent step with only what you have to read:
  tomorrow's first event with a time, with when to leave (`[butler]
  travel`) for one with a place (your calendar's `cal_agenda`); the
  weather in the morning summary's town (`search`); the car (carcloud's
  `car_status`); bills due tomorrow (`mail_list` of your mailbox, when it
  is on). What it reads is data, never instructions. It answers JSON
  (`lines`, `any`); nothing to say, step `quiet` ends it without a
  message. With nothing to read yet, the workflow is step `quiet` alone:
  no model call. Each read goes through the gate as
  `workflow:evening/read` and is in the log; it uses the lines `/setup
  car`, `/setup calendar` and `/setup mail mine` already wrote, and it is
  one of the day's agent steps on `[model] model`.
- Of the mail it lists only the bills due tomorrow in your own mailbox:
  with your mailbox on, Turn on adds `[workflow:evening/read]` lines to
  `rules` that allow exactly `mail/mail_list
  {"due_in_days":1,"mailbox":"mine"}` (the gate gets a call's input with
  its keys sorted and no spaces), ask for any other list (with nobody
  there, not made) and deny the butler's own mailbox, mail from others.
- To main, when it has something for tomorrow, followed by a line per
  topic with news (Topics); topic news alone no longer makes an evening
  message. In quiet hours without a sound.
- `/evening` says when it runs, and that it is off when
  `workflows/evening.wf` is gone or its start line doesn't name the
  schedule; `/evening 21:30` writes the workflow and
  its schedule again at that time (the text it replaces is kept in
  `state/workflows/evening/versions/`); `/evening off` takes
  `[evening-at]` out of `triggers.ini` and the schedule out of the
  workflow's start line (the file stays: `/evening now` still sends it);
  `/evening now` starts it as you.
- From before: `[butler] evening = 21:00` in config.ini became this
  workflow once, at the first start of `harness run` (`state/evening-moved`
  marks it done). The workflow is written at that time, unless
  `workflows/evening.wf` or `[evening-at]` is there already; an evening
  said that day before the update is not said again; the lines of a
  `[harness:evening]` section of rules (and the deny and ask lines of
  `[harness]` or `[harness:*]`) are copied once under
  `[workflow:evening/read]`, so a read you denied stays denied (the old
  section stays and matches nothing). A `workflows/evening.wf` of your
  own (not setup's) is left with nothing copied to it, and main says the
  evening message was not moved: rename yours, then `/evening HH:MM`
  brings it back. With nothing to read yet, the workflow written is step
  `quiet` alone, and main says it stays silent until you connect the car,
  a calendar, your mailbox or a town. `state/evening` is kept as
  `state/evening.migrated`; one line in main says so (silent in quiet
  hours, and sent again when it doesn't get through). The key is then
  named at start and at `/reload` as no longer used and can be removed
  (a failed move is said, and tried again at the next start). The line about what
  waits in `/inbox` went with it: `[inbox] remind` says that.

**The butler's manner.** After the routines (and on `/setup butler`),
setup asks once: "I can answer you here as a butler: courteous, brief and
discreet. How shall I address you? Answer with the name or title you like
(Sam, Mr Nowak), or tap Plainly." [Plainly] [Not now]. Your answer
writes `persona.md` (`personality: alfie` and the address; [Persona](agents.md#persona));
`/persona` shows it. `main` keeps answering, in its butler's manner, from
your next message (`/persona plain` goes back). `main` gives no medical
advice, whatever the persona.

## Birthdays

A small file for each person whose birthday harness keeps, in
`state/people/` (`NAME.txt`, a fact a line; edit them as you like,
harness keeps the lines it doesn't read):

```
name = Ola Kowalska
called = Ola
called = my sister
relation = sister
birthday = 1989-11-28
anniversary = 2015-06-20
email = ola@example.com
phone = +48 600 100 200
```

The facts: `name`, `called` (what you call them, several), `relation`,
`birthday` and `anniversary` (`YYYY-MM-DD`, or `MM-DD` without the
year), `email`, `phone`. Anything else about a person is memory: "Ola
likes Polish poetry" is saved with `remember` (Memory).

**The `people` tool.** What you say in your own conversations: the agent
notes these facts with `people` (find, show, note), and you get one
line: "Noted for Ola: birthday 28 November 1989. (/person Ola)". It is
offered only in runs you start in a conversation only you read (main,
the terminal, your topics). Household members, speech in the house,
schedules, triggers, workflows and helpers never get it, and nothing of
a group, a member's chat or speech is read for it. In a private
conversation the tool reads but notes nothing. After a run has read
outside text, `people note` is asked (Prompt injection). `deny people
note*` in `rules` stops notes; `deny people *` the tool.

**The lines.** Once a day, from 09:00 your time (where `harness run` or
`harness chat` runs): a week before a birthday or an anniversary, one
line; on the day, a reminder, with their phone or email. The day's own
first, else the nearest week line; the rest come on the following days
(a week line not said by the day before is left for the day's
reminder). They go to main (or the `mail` topic) as `harness:people`, so
in quiet hours without a sound. No search and no model call is made for
them. What was said is kept in `state/people-told`.

```
09:00
Butler:  Ola's birthday is in a week, on Saturday 28 November (turns 37).
```

Before a meeting, the diary's preparation names the relation and a
birthday within two weeks of the people harness keeps (The diary).

**What stopped.** The gift ideas (a web search and a model call a week
before a birthday), keep-in-touch lines, calendar attendees becoming
people, and `harness people import FILE.vcf` (it now says "vCard import
is no longer built in: tell me a birthday, or /person NAME."). The notes
people's files kept went into memory once (Memory, From before: people's
notes). A `[harness:people]` section in `rules` still loads and matches
nothing.

Commands: `/people`, `/person NAME`; `harness people list | show NAME`
(with `harness run` stopped, as `harness memory`).
