# Apps

An app is a folder of web files in `apps/NAME/` with an `app.ini`, which
harness serves to your browser. It reads what its manifest lists and asks
harness to act; it holds no secret, moves no money and loads nothing from
another host.

```ini
[app]
name = reading-list      ; its folder: a-z, 0-9 and -
title = Reading list
description = Links I saved, with notes.
reads = files            ; any of memory, inbox, log, files
files = reading/*        ; workspace paths it may read and act on
acts = write_file, fetch, run:main   ; tools, SERVER/TOOL, run:DEFINITION
to = main                ; where its questions are asked
```

`harness run` and `harness chat` start the app server on 127.0.0.1 and
print its link, made new at each start (`[apps] on = off` in config.ini
switches it off; its port is fixed, for the desk, and lets you reach it
over `ssh -L`). The page lists the apps; each opens in a frame of
harness's page that keeps it away from that page, other apps, cookies
and storage, and whose rules let it load nothing from anywhere but
harness. Requests under another name for this machine (localhost) or
from another site are refused. An app's files may be HTML, scripts,
styles, JSON, images, fonts, text and Markdown, 200 files and 4 MiB at
most. What Finder and Windows Explorer leave in a folder (`.DS_Store`,
`Thumbs.db`, `desktop.ini`) is no part of the app. A script or an `on...=` handler written into a page never runs:
scripts go in files of their own.

**Needs you.** The header of harness's page, above every app, says how
many inbox items are open ("Needs you 3", and "Urgent" while an urgent
one is, or an urgent alert nobody is on yet; with no item open the list
says how many and where to answer, as the desk and the Inbox do). A press
on it lays the list over the page: every open item,
urgent ones first, then the oldest, each whole and none folded: its text,
and the draft an answer would send, with its choices and a text box where
the item takes text. An answer that allows something is taken only once the
item's title, its text and its draft have been in view from the first line to
the last, and while the answer itself is, at least half of it; "Show all"
leads to the lines not seen yet. Where the list fades over its last 40 px,
a line isn't read, while an answer still counts in the upper half of the
fade. An answer lower than that is dimmed as one that is off; a press on it
brings it into view. "Deny" and its like answer at once. The list never opens by
itself and pushes nothing, so the app keeps its place. Escape closes it
and keeps the words; a press in the app doesn't close it while a field
holds text. The keyboard goes to the app only by a press on it or with
Tab: an app that takes it by itself is hidden until the list closes, and
a line says so. While a field holds text only its "Send" answers. Words typed
and not sent go with the tab, as on the desk and in the same place: they
stand in the same item's field again after a reload, above another app and
on the desk (docs/desk.md). An item that
is closed elsewhere meanwhile, or expires, stays with its answers off:
with what was typed in it, or the focus, until "Dismiss"; with the mouse
or the pen on its answers, until the pointer has left it. A press counts
from where it began, as on the desk: held down until an answer comes on,
or begun on another item, it answers nothing. The second press
of a double click answers only the item the first one was on, and where
the list moves the focus by itself nothing scrolls under the pointer.
An answer there goes the same way as Telegram's buttons and the terminal's keys (the log
says `via bar`); the first answer wins and the other places are updated. It
names the item by its number and by when it was made, so it can't land on
another item that has the number by now (docs/desk.md).
Apps can't reach the list or press its buttons: only the owner answers.

**A live session.** While one runs the same header says so before "Needs
you", in the words of the desk's floating window: "Live session: Safari
until 14:02", with "paused" and "dry run" where they are so. Where the
header is narrow it says only "Live session". It leads to the desk, where
"Stop session" is, and goes when the session ends. It keeps clear of the
widest words "Needs you" can come to say, so it stays where it is whatever
the count.

**harness not answering.** The same header says so, from the second miss in
a row, and what was read stays. A restart ends every session and every
link: an app opened on the desk then says "Signed out. Open the desk from
the Gweyn Harness app.", as the desk does, and a page opened by its link
says that the link is from an earlier start. What Log and Files say of a press
then agrees with it ("Not opened: signed out."), and nothing is asked on. In a
narrow window the header's line stands at the foot of the page, and what Log
and Inbox say at their foot stands above it. Once
you are signed in again, in another tab or from the Gweyn Harness app, the
page takes its new link by itself, and Inbox, Log and Files go on where they
stand, with what is typed in them. An app of your own isn't loaded without
you: "This app is from an earlier start of harness." has "Reload" beside it.
Back to a page from before the restart opens Inbox, Log or Files at today's
link too, where it stood. While an app hasn't loaded, the page says
"Loading…" in its place, and when nothing comes, "The Log didn't load." with
"Try again".
When harness itself was replaced meanwhile (an update, a new build), the same
line says "harness was updated." on every page, the built-in apps' too: the
page's own scripts are the ones of before. It stands in place of "This app has
a new version.", which its "Reload" brings along. "Reload" waits for the reply
to an answer that is on its way, 3 s at most.

**The theme.** The page and the app in its frame wear the owner's theme. A
change made elsewhere reaches the open page with the answer its header
reads anyway; it then tells the app: `postMessage({ theme: "dark" })`
(`system`, `bright` or `dark`). The built-in apps listen; an app of your
own can, and should take it from `window.parent` alone. Three more such words go
between the page and the built-in apps alone: where the app stands (its
address and what it keeps with it), that no answer can come any more, or
from which address after a new start, and how much of the frame's foot the
page's own line covers.

**The order of the apps.** On the page of apps and under the desk's Apps the
built-in ones come first, then the others by title, in the way Files orders
names (below): "App 2" before "App 10". Between two with the same title the
name decides.

**The order of Files.** Folders first, then files, each by name without
regard to case and with numbers by their value: `file-2.txt` stands before
`file-10.txt`.

**Rows that open.** In Log and Files the second press of a double click
opens nothing, nor does a press in the first half second of a list that
was just drawn or moved, and Enter held down opens one row, not one after
another. The half second counts from the first frame that shows the list, and
anew if the window was hidden before it was over: a list drawn in a hidden
window takes no press at the moment the window is back.
The folders in the trail of Files stay where they are and take a press at
once, unless the page was scrolled with the new list.
A run opened in Log leaves its list of runs as it is; those that started
since wait behind "1 new run". A run of the list that ended says so in
its own row; one that harness was killed in says "Cut off: harness
stopped." there after the next start, by the line it has in the log then. A run or a file the page's address
names (Back, Forward, a reload) that could not be read because harness did
not answer is asked for again until it does. In Log it is let go of as soon as
you go elsewhere: by typing in the filter, by pressing another run, or by "All
lines". The address then names what the page shows, and nothing opens by
itself over what you typed.

**Where Log and Files stand** when an address is come back to, by Back,
Forward or a load of the page (Cmd+R, or F5): where it was left, with the open
run or file and the filter. Log keeps the line or the
run at the top of the window by its number, the filter's words and whether all
runs are shown, so lines written meanwhile move nothing; if that line is no
longer there, the nearest newer one stands in its place. It keeps them in the
browser's history, not in the address, and harness's page keeps the same for a
load of its own. The address opened anew, from the desk or typed, starts at
the list. Files keeps how far the page was scrolled. A press or a scroll of yours (by the wheel or a key) before the page
is there ends the going back; Shift alone or a sideways swipe doesn't. Back
puts the focus on the row that was pressed there, in a window of any size, also
when the page was loaded in between. Where that row is gone by then, it is on the
one in its place. A load of the page moves no focus.

**What is open in Files** is read again when the page is shown again, and
every 20 s in sight. Rows and lines that are there still stay where they are,
with the focus and the words you have selected. A file or folder that is gone is said ("Not shown: no such
file or folder.") over what was read of it. A screen reader announces what your
own press brought, not what such a reading finds. A path the app may not read
is not asked for again by itself: each such call is a line of the log. An
answer that isn't there after a minute is given up, and asked for again.

**What Log says of a line.** Its event and what it is about, then its other
fields by their names in the log: an item by its number, title and answer, a
model call by its model, a command as typed, a message with what stood in
front of it ("[check]"). Of a message that was sent it says the text, harness's
own lines behind it as "added by harness: …", its files, whom it went to, why
it did not go and the item it is kept as; its other fields (how it was cut and
handed over) are left out. "Not sent yet" is a message kept to be sent again,
"Sent in part" a long one whose first messages arrived and the rest did not,
"Held" one over its conversation's hourly limit, "Sent without its file" one
whose words arrived alone, "Sent with 1 of 3 files" one that arrived with some
of them ("Sent, but not whole" in a log of before 0.5.2, which has no count).
"Sent later" is one whose channel asked to wait ("Channel asked to wait: 20 s"
is the line of that): it goes out there after that, and has a line "Not
delivered" if it doesn't get through ("Not delivered: the topic's card" of what
is no message of its own); "Sent in part, the rest later" the same of
one whose first messages had arrived.
Where the event is what was tried, the row says
first what came of it: "Alert 2 not placed", "Workflow message not delivered",
"Still not sent". Such a line isn't found by its event (`rang`). A
long text opened with "Show all" keeps its paragraphs; harness's own lines are
one of them. A reply that is not whole says "cut at the model's output limit".
No line is left out. The line of an undo names the run it was for ("Files · Run
15"), is found by `run 15` and stands on that run's page. It says what was put
back and what wasn't, in the words of `harness log session`: "Undone: 3 files in
notes; 1 changed since, left as it is", "Undo: nothing put back in notes". A file
nobody changed can stay too, where harness keeps no copy of what stands there: "2
left as they are: no copy of them is kept", in the line of a restore as well; a
restore also says "run 202 had a command going there" of a run that harness was
killed in. The line of such a command that `/stop` ended, or couldn't, names its
run, is found by `run 202` and stands on that run's page, as in `harness log
session`. Where a line says
what outside text its run had read, a case is "the case “NAME”" and a job "the
report of job 3", as in harness's questions. The run of a schedule is
"Schedule: NAME", of a goal "Goal: NAME", of a trigger "Trigger: NAME"; one
you started by hand says "started by you". A run's title stands in quotation
marks where it is the words of your own message. The filter looks at these
words, without the marks, and at the log's own kind and event; `line 51` is the
log's line 51 (and what says "line 51" itself). Where "Verify the log" finds the
chain broken it names the line by its number and time, and `line N` finds that
one also when it is older than the lines the page has read.

These pages and the built-in apps are set in the desk's fonts, served
beside their stylesheets (`/s/TOKEN/fonts/NAME.woff2`,
`/a/TOKEN/fonts/NAME.woff2`) and loaded as the page starts, as TOKEN ends with
this start of harness. An app of yours that asks for one of these
names and has no such file gets harness's, so a fork looks as the app it was
made from. Nothing answers without this start's token,
a font and the stylesheet included: an old link, an unknown app or a save
that is no longer waiting gets a 404 page that says so, holds its own few
rules and loads nothing.

**What an app can call** (`fetch('api/...')` from its pages; JSON; stored
secrets masked):

| Call | What |
|---|---|
| `GET api/info` | its name, version and manifest |
| `GET api/memory` | every memory: id, in_prompt, created, touched, body |
| `GET api/inbox?state=open\|all` | the inbox's items (never their tokens), with `utc_offset`, `conversations` and `alerts`, how many urgent alerts nobody is on yet |
| `GET api/log?after=SEQ&limit=N&wait=S` | log lines after SEQ, the newest N, with `utc_offset`; `wait` holds up to 25 s for a new line. A run's lines have its title as `run` ("Schedule: morning"), its first has `by` "owner" when you started it with `/trigger run` |
| `GET api/log/runs`, `api/log/session/RID`, `api/log/verify` | as `harness log runs`, `log session` and `log verify`; the check as `ok`, `lines`, `broken_at` (the first line that doesn't fit, or 0), `missing` (the last line harness wrote is not in the file), `wrote` (that line's number) and, with `broken_at`, the `line` that stands there, if it is still one of the log's, or, with `after`, the line before it, where the file can't be read as lines from there on; the runs with `utc_offset`, `conversations`, which are `running` now and whose title (`label`) is the message's own words (`said`), a session's lines with `utc_offset` |
| `GET api/files?path=P` | a folder's entries (2000 at most; `"more":true` when it has more; `"links":N` when it holds links, which are never followed), a text file up to 1 MiB, or an image |
| `GET api/data`, `GET\|PUT\|DELETE api/data/KEY` | its own data: 1000 keys of 256 KiB, in `apps/NAME/data/` |
| `POST api/act {"tool","input"}`, `GET api/act/ID?wait=S` | one tool call; `running`, `asked`, `done` or `refused`, with its output |
| `POST api/run {"agent","text"}`, `GET api/run/ID?wait=S` | a run of a definition; its answer goes to the app |

Times in these answers are UTC. `utc_offset` is harness's own zone now, in
minutes east of UTC (`[chat] utc_offset`), so a page can show them as the
desk does; `conversations` lists each conversation the answer names once,
as `{"name","title"}`, the title being what the desk shows ("Main", a
topic's title, else the name).

Where the zone's clocks change, `utc_changes` comes with `utc_offset`:
`[[0,60],[1774746000,120],[1792890000,60],...]`, in order, each a moment
(Unix seconds) and the minutes east of UTC from then on. It reaches from
ten years back to the end of the second year ahead. A time goes by the
last entry that isn't after it, so one in July shows as it was in July,
in December too; without `utc_changes`, by `utc_offset`.

A read the manifest does not list is refused before the gate. A listed
one passes the gate as `app_read NAME memory|inbox|log` (allowed unless
a rule says otherwise: `deny app_read * log` stops every app reading the
log); a file passes as `read_file` for `app:NAME`, so file rules and
folders.ini apply, and only paths in `files` are shown. Reads are logged
once per page load and subject, refusals every time.

An act runs only when its tool is in `acts` and its path in `files`;
then it passes the gate exactly as the agent's own call would, started by
`app:NAME`: the same rules and defaults, the question in the app's `to`
conversation with `[app:NAME]` in front, and "Allow 24 h" kept for that
app alone. Two acts at once per app, four in all, each at most `[apps]
act_seconds` (120); `/stop` ends them. `run:NAME` starts a run of that
definition, labelled `app NAME`: one per app at a time, `[apps]
runs_per_hour` (20), and it takes a place among `concurrent_runs`. An
app's acts never call a money tool, nor does a run it starts.

**How the agent builds one.** In a conversation with you, the agent can
copy an app into the workspace (`app_draft`, into `app-drafts/NAME/`),
change it with `write_file`, and ask to install it (`app_save`). Harness
checks the folder, copies it, and asks you every time (no "Allow 24 h",
no rule lifts it): the question shows the version, what it reads and may
do and how that changes, app.ini in full, and each file's size and
SHA-256, with a link ("Review every file") to a review page that shows
every file in full, app.ini too, each with its size and SHA-256, and the
draft running with no reads or acts. The link is there while the save
waits, wherever the question is, and answers nothing. A character that
hides or reorders code is marked there and written as its code
(`\u{202E}`), as it is under Needs you, in the Inbox, the Log and Files.
What was copied when
you were asked is what is installed, whatever happens to the draft
meanwhile. If the app's files changed outside harness since it was
approved, the question says so and lists all the save would read and do,
not only what is new. The
agent writes `{app:NAME}` in a message and harness puts the link in as
it is sent, so no link reaches the log or the model.

**Versions and forks.** Every save is a new version, and the last ten
earlier ones are kept: `harness app versions NAME`, `harness app revert
NAME N` (version N's files become a new version; the app's data stays).
With each one harness keeps a record of what was approved, and brings
back only what matches it: files changed outside harness stay in
`state/apps/NAME/versions/N` and `versions` says so. A version kept by
0.5.1 or earlier has no record: copy its files into `apps/NAME` and
approve the app to use it (a file only the newer version had stays there
until you delete it). `harness app fork NAME NEW` copies an app, a
built-in one too, under a new name for you or the agent to change. Of an
app of yours it copies only what was approved: one whose files changed
outside harness has to be approved first. Inbox, log and files are built
in and change with harness.

An app is served only as approved. A file changed afterwards by a
command or by hand stops it being served ("changed outside harness" in
`/apps` and the log) until `/app approve NAME` (or `harness app approve
NAME`) approves it as its files are now, as a new version. Its `api/`
stops with it, its page says so, and the desk's Apps and the page of apps
mark it "changed". `/apps` lists
the apps, whether each is served and why not, with links while the
server runs; `/app rm NAME` removes one with its data and versions.

Limits: the links work only on the machine running harness, until it
restarts; whoever has a link and reaches that machine's 127.0.0.1 can
open the apps, and Telegram sees the links it carries. The browser's
rules for an app don't cover WebRTC or DNS prefetch, so an app could
leak what it reads that way: install apps you would let read what their
manifest lists. An app's browser storage lasts one start; its `api/data`
lasts.
