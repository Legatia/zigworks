# The desk

## Desk

The desk is harness's own window on this computer, and with no Telegram
bot the only way in: replies, briefs, task results, items, urgent alerts
all reach it, and a message's own buttons (quick replies,
Undo, Taken, I'm on it) are pressed there; files a post carries are kept in
`state/desk-files/` and named on the desk. Posts to a group or a member's
chat aren't sent while Telegram is off. With Telegram on, a run's Undo is
under its message on the desk too: pressed in either, the outcome stands in
both; quick replies and Taken are pressed in Telegram then. With a bot
token stored and nobody paired yet, harness's posts go to the desk once you
have written there, of their buttons only Undo, and a post's files aren't
delivered until you pair. The avatar takes most
of it, the chat runs along the bottom, and the side panel holds Needs you,
Conversations, Apps and Lately. It's a small app of its own, `harness-desk`, that shows
harness's pages in the system's web view (WKWebView, WebView2, WebKitGTK);
harness serves them on the app server's port, on 127.0.0.1 only.

```
harness open              # start the desk app, or bring it to the front
harness stop              # ask the running harness to stop, and wait for it
harness autostart on|off  # start harness run when you log in, or no longer
```

`harness open` looks for `harness-desk` beside harness (on macOS also
`harness-desk.app` in Applications) and says so when it isn't there.
Closing the window leaves harness running. `autostart on` writes a
LaunchAgent (`~/Library/LaunchAgents/com.legatia.harness.plist`), an XDG
autostart entry (`~/.config/autostart/harness.desktop`) or the HKCU Run
key's `harness` value; each runs `harness --home DIR run` at login.

**The port.** `[apps] port` is fixed: `harness init` writes a free one, and
an install with `port = 0` gets one at its next start. If it's taken at a
start, harness tries the next ten, writes the one it used and says so. At
each start `state/desk.json` names the binary, the port, the data folder
and the version, which is how the app finds harness's port. (The app runs
its own copy of harness, not the binary named there.)

**Getting in.** The app writes `state/open-request`; harness answers with a
one-time code in `state/desk-code`, good for 60 s and once, readable only
by you (on Windows the file gets an access list of its own, with you as
its one entry, wherever the data folder is), deleted when it's used or
runs out. The app opens
`/enter?code=…`, and harness answers with a session cookie (HttpOnly,
SameSite=Strict, no expiry) that it keeps in memory only: a restart of
harness ends every session, and the app enters again on its own. Nothing
reusable is written to disk. Without a session every address of the desk
says "Signed out. Open the desk from the Gweyn Harness app."

**After an update.** The pages are in the program, so a page that stayed
open over an update, or over a new build, runs the scripts of before. Once it
is signed in again the bar says "harness was updated." with "Reload" beside
it; nothing is loaded anew without you. "Reload" keeps the open conversation,
the words typed in every conversation, under an item and in "Your own words"
of Settings, and messages on their way; it doesn't keep the open Settings
dialog, a photo being fitted or what stands in a connector's form. It waits
for the reply to an answer that is on its way, 3 s at most. While a live
session runs, or harness isn't answering, the bar says that first. When
the desk app signs in again it loads the desk anew by itself.

A limit: a program running as you on this computer could read the code
file within its 60 s, or talk to harness the way the app does. That's the
same as for any local app. harness's own commands run sandboxed when
unattended, and on the host only with your approval.

The data folder is trusted: its `config.ini` decides what harness runs,
and the app runs harness with the PATH recorded in `state/desk.json`.
Don't open a folder someone else prepared with `--home`.

**What it shows.** The avatar's state comes from harness's facts, never
from what the model wrote:

| State | When | Frame |
|---|---|---|
| urgent | an urgent item or alert is open | red |
| speaking | the desk is reading a reply aloud | cyan |
| needs you | an inbox item is open | magenta |
| live session | harness clicks and types in an app | cyan, with a sweep |
| working | a run is going | cyan, with a sweep |
| quiet | quiet hours | dimmed |
| resting | none of these | grey |

**Theme.** The desk is dark or bright: the sun or moon button in the top
bar switches, and Settings has System (the computer's own setting), Bright
and Dark. The choice is kept as `[desk] theme = system | bright | dark` in
config.ini and applies to the desk, to the pages of apps opened from it
(an open one follows a change within seconds) and to the window (macOS;
on Windows and Linux the page changes and the window's own frame stays the
system's). The stage's frame stays dark in both. The colours ease
for a quarter of a second; with reduced motion, or from the keyboard, the
change is instant.

**Avatar size and folding.** The button at the stage's lower right makes
the avatar small, docked in the window's lower right corner with one line
of status, and gives the chat the whole column; the same button brings it
back (`[desk] avatar_size = large | small`). Conversations, Apps and Lately fold
under their headings, "Your own portrait" in Settings starts folded, and a
long reply shows its first lines (12 with the small avatar, 5 with the
large one, 4 in a low window) with "Show all" (the focus on a link under
the fold opens it too, and the page moves no further than the link takes).
An open item never folds: its text stands there whole, in the chat and
under Needs you, and its title stays in view while the rest of the item
scrolls beneath it. A new item too tall for the chat is shown from its
title on. What came of a message's button you pressed (Undo, a quick reply)
is brought into view under the message, or from its first line on where the
chat is too low for all of it; so is why an Undo did nothing. If you have
scrolled away from the message meanwhile, the chat stays where it is. A
button that had the keyboard's focus leaves it to its message.

When the window changes its size, or a phone is turned, what you are at
stays in view: the field, button or item with the focus (of an item taller
than the window its first line), or else the item or line at the top of what
you had scrolled to. It is the latter when Needs you was
the last thing you scrolled or touched, whatever you pressed before that
(Send, Settings): the focus stays where it is, and is in view again when you
type or press Tab. Making the window as it was brings back what it showed,
the top of the page too, as when a phone's keyboard comes and goes. In one
column an item is answered under Needs you: the focus goes from its answer
or its field in the chat to the same one there, the words and the caret with
it, or to "Answer under Needs you". When the window is wide again it goes
back to the chat's copy with all that stands in the field by then, unless
the chat's copy has words of its own or the field under Needs you had some
before. The answers take no press for the
first half second there either. In Settings an open explanation is placed
anew: whole, or its foot fades where there is more of it. It closes when its
"i" is out of view, unless you are at that or in the explanation.

When an open item is answered or withdrawn, here or anywhere else, the one
you are reading under it keeps its place in the window. Where the list has
become too short for that, it stands at the top of what you see of the list.
Answer an item here, and the next open one comes into view, also with the
mouse where you left it after the press. Has the mouse gone on, or have you
scrolled since (wheel, finger or key), nothing moves under you, and the next
item may stand out of view; the next key brings it into view before it does
anything.
A press that was on its way to the item that went does nothing to what lies
in its place now (another item, a conversation, an app) for half a second.

**What allows is read first.** An answer that allows something ("Allow
once", "Always allow", "Approve", "Send" of a draft) is taken only when
the first and the last line of the item's title, of its text and of its
draft have been in view, and when at least half of the answer itself is
in view as it is pressed. In view is what you see of the window: zoomed
into the page, the part you are zoomed in on. Where a list fades at its
foot, a line isn't read, while an answer still counts in the upper half of
the fade. An answer lower than that is dimmed as one that is off; a press on
it brings it into view. Blank lines before and
after the words, and characters that show nothing, are no line. What you
scroll over between the first and the last line counts, however fast
(End too); a text that one turn carries past with nothing of it in view
wasn't read, nor what the page or the browser scrolls over by itself
("Show all", the Tab key, another size of the window). Until then it is
dimmed, and "Show all" beside the title leads to the first line not seen
yet, pressed again to the last. What was read stays read, in both lists,
however the page is scrolled, resized or drawn again; other words, or
another item, are read anew. "Deny" and the like are always on. A press
counts from where it began, on that very answer: a key or a button held
down until an answer comes on, comes into view or comes to rest sends
nothing, nor does a key held since before the window had the keyboard.
When the answers move under a press, the item says "The answers moved.
Press again."

A run that ends with a reply gives a brief smile; one that ends in an
error, a look of concern. The status card says what harness knows: the run
going (your message's first words, "Private message" in a private
conversation, or "Schedule: NAME", "Goal: NAME" and so
on for one that started by itself; `said` in the state's `runs` is true
for your words only),
its helpers and how long; the app a live session is in and until when ("Safari until
14:02"; with the small avatar "Until 14:02"); how many items are open ("2
open items", "1 urgent item"), or "Nothing needs you."; the next thing
coming. When the chosen avatar can't be loaded or drawn, the stage says
why.

**The chat** is main or a topic, the same conversations as Telegram.
The desk waits for no channel: an answer stands there at once, and then
goes to the conversation's channel (Telegram, WhatsApp, iMessage). When
that doesn't take it, the line under the answer says so, and what happens
next: "The answer is not delivered to Telegram yet; harness sends it again at
14:07." while harness sends it again by itself (after 5 minutes, then 10, 20
and so on up to 2 hours between tries; "yet." alone while its channel asked
to wait and it goes out once that is over), and
"The answer was not delivered to Telegram." where it does not: dropped, run
out, or waiting for you in the inbox, and then with what you can do: "Send
again under Needs you sends it." A long one goes to a channel in
several messages; where some arrived and a later one did not, the line is
"Only the first part is delivered to Telegram yet; harness sends the rest
again at 14:07.", or "Only the first part
was delivered to Telegram.", and only the rest is sent again, as plain text
with each link's address behind its words. Its card under Needs you says the
same, with "Send again" and "Drop" under it. Once it got through, the line goes. The answer to a command is not
sent again: neither an item it opens, nor `/overview`, nor a topic's
`/card`. "Send again" on the card says "Sending to Telegram." and the item
is off the list. When it doesn't get through it is there again, and the line
on it and under the answer says why: "Still not delivered to Telegram: it
answers with an error.", "... it can't be reached.", "... it asked to
wait." or, for a reason harness has no words for, "... it was not sent.";
where harness tries again by itself all the same, with when: "...; harness sends
it again at 14:07." ("... again now." when that time is over: the computer slept
meanwhile). Pressed in Telegram, that is said there too. Each chat gets what the
desk left for it in its order; one that
hangs holds up no other, and an urgent trigger's alert goes ahead of what
waits, as does each further step of it. Reminders, notices and the other
lines harness says at their time wait 15 seconds at most, then they go
ahead too. What a step of `/setup` says and asks goes out once the step is
done, so no other step waits for a channel. When harness stops, only the message that is being sent is waited
for: the rest is not sent, and each has a line `not delivered` in the log
(`why`: "harness stopped"). A stop by a signal gives them 2 seconds.

A channel that asks to wait (Telegram's "Too Many Requests") holds up no turn
and no command either: the answer has its line, the next message is answered,
and what goes to that chat follows in its order once the wait is over. One
that asks for more than 60 seconds, or again after each wait, didn't take
the message. An answer that still waits when harness stops is kept as an item
and goes after the next start. `/setup topics` and `/conversation new` say
"Telegram asks to wait 20 s." and are to be sent again.

A question Telegram didn't take says "Not delivered to Telegram.". With a
desk page open it waits for your answer there, as long as any other
question; with none open its call is not allowed, at once. An answer given
on the desk counts whatever Telegram does with the question.
What you type there is your turn, as if typed in Telegram; Telegram gets a
quiet "You, on the desk: …" first, so the phone's thread reads right
(`[desk] echo = off` turns that off). Enter sends and Shift+Enter starts a
new line; a message is in the chat at once, marked "sending…" until
harness has it, and is back in the field with the reason if it wasn't
taken. What is typed and not sent belongs to its conversation: opening
another one keeps it, and a message refused
meanwhile goes back to its own conversation ("Not sent to NAME: …", and
"Not sent" in its row), never into another's field. If that conversation
is gone, the text stands under the chat, to copy. What is typed and not
sent, in an item's field too, goes with the tab, as do your own words in
Settings while they are not saved: the page puts it in the tab's own
storage (`sessionStorage`) only as it is left, and the next desk
in that tab takes it back and removes it there. What is typed on the card of
a question for a secret isn't among it. An item's words go back
only into the same item: the same number and the same time it was made.
While the page is open they stay the item's as well: words typed in the
chat's copy of an item stand in its field under Needs you as soon as that
copy goes (another conversation is opened, or the window is made narrow),
after any that are there already, and its other answers stay off.
"Needs you" above an app (docs/apps.md) keeps its items' words in the same
place, so what was typed in one stands in the other.
A reply's Markdown is shown as Telegram shows it: bold, italic, code, code
blocks, `- ` lists, a heading as bold, and links, by the rules of
`src/markdown.zig`. Only http and https addresses are links, they open
outside the desk, and one whose words don't show the host it goes to has
the host after it: "the school's page (example.org)". An item is never
formatted, in the chat or under Needs you: you approve exactly the
characters shown. One that hides or reorders text comes as its code
(`\u{202E}`), in a marked box, as in Files. Your own messages stay as typed too.
Buttons answer items as Telegram's
do; while an item's own field holds words, only the button beside it
("Send", "Answer") answers it, in its other list too. While an answer is on its way the item takes no other, in
neither list, whatever conversation is opened meanwhile; a refusal is said
in both. Other words than those sent, typed in the other list, stay after
it, closed, until you dismiss them. An item that is answered elsewhere or runs out while its
field holds your words, or while the focus is in it, stays until you dismiss
it; with only the pointer (a mouse's or a pen's) on its answers, until that
has left it; and between two items you are on in one of these ways, until
you are on neither. In place of its answers stands how it closed, as harness
recorded it ("Answered elsewhere.", "No answer in time.", "Withdrawn: its
run stopped."), and only "It is closed." when it is not among the last
twenty of the past hour, or when your own answer from here had no reply and
may have been the one. A press on an item that has closed is told how, as in
Telegram and the terminal: "Already answered: allowed once, 14:03." What
comes after it is held for half a second, as every new item is (counted from
the first frame that shows it, and anew if the window is hidden within it). One without
a title is titled by its kind. A title is the first line of its item's text;
where harness cut that line (at 200 bytes) the title ends at its last whole
word with "…" and the text goes on from there, so no word stands twice, here
and in the floating window, the bar and the Inbox app. No item can be
answered while harness isn't answering. Words typed while one approval
waits in that conversation answer it as a message in Telegram would (it is
denied, the agent goes on with your words; see Inbox), and stay in the
chat, also after a restart. With several waiting harness asks which one you
mean; that stays there too. The desk keeps each conversation's last 50
messages in memory, filled from the log at start; a private conversation's are never on disk, so
after a restart its history starts empty and the desk says so. A message
that harness never answered, because it stopped or was ended, has a line
under it after the restart: "Not answered: harness stopped.", or "Not
answered: harness stopped before you answered." where a question was open.
A message that still waited in line is there too, with the first line under
it; only a voice note that waited is not, since it has no words yet. A
message you forwarded is someone else's words: the desk shows only its
answer, or "A forwarded message was not answered: harness stopped." Under
what you stopped yourself it says "Stopped." What harness answered itself (an
error, a limit, an empty answer) stands there again. Behind each of these
lines stands what the run changed. A task's or trigger's run that harness's
stop ended has such a line when it changed files: "[check] Not finished:
harness stopped.". When harness was killed, what the run changed isn't known;
where its folder wasn't as it was before the run at the first start after
that, the line says "It may have changed files in notes/." and names the
`/restore` that puts the whole folder back, unless the folder has a later
snapshot (that would take back later work too). A folder that isn't there then
is looked at again at the next start: "It may have changed files in notes/,
which isn't there now." A command of the run that outlived harness is named
before that: "Its command `sleep 25` is still going; /stop ends it." Where no snapshot was taken
before the run (the folder is over the limits, the disk was full), it isn't
known whether files changed, and the line has no `/restore`. It says the same at every
later start, whatever you change there. A message's Undo button is gone after a restart; while the run can
still be undone, `/undo RUN` stands behind it ("Changed 1 file in notes/.
/undo 4186"). Send it to undo the run. An open
page keeps up to 200 while you read further up; where older ones are left
out it says "Earlier messages aren't shown." The
microphone ("Record a message") shows when `[voice]` is set: what you say
is transcribed, shown in quotes, and taken as typed, in the conversation
the recording was started in. Under it the desk
names where recordings go: the `[voice]` provider and its host. Nothing is
read aloud while the microphone is open; the replies that came meanwhile
are read after it. A recording harness didn't take is kept ("Recording not
sent: …"), with "Try again", until it is taken, dismissed, or another
starts. It goes with the tab like a text, up to 2 MB; with a bigger one, or
while one is being recorded, the browser asks before the page is left.
**A question answered in words** is a card in the chat like any other item,
with a field and "Answer", and shows its outcome when it closes. What you
type in the message field answers it too while it is the only one open in
that conversation, and the line over the field says so before you send
("Sending this answers the open question."). The line comes half a second
after the question was read, and until it is there, Enter and Send do
nothing: the words stay in the field, and the next press does what the line
says. They don't answer a question when its text hasn't been in view, or when
it asks for a secret (a password, a PIN, a token, or any "code" but a QR
code; in German inside a longer word too, "Routerpasswort"): that one is
answered on its card. With an approval open
beside it, your words deny the approval ("Sending this denies the open
question."). When the approval has just opened that line is there at once,
and Enter and Send do nothing until it has stood for half a second. They do
nothing either for half a second after the line's question closed, or
another took its place: words meant as a no to it aren't sent as a message.
So it is with words that come back into the field, from another conversation
or as the page is loaded again, when what their line said no longer holds;
and with a "no" typed only as the approval closes.
A message sent while two or more such questions are open is a
message, and harness says what it waits for ("Queued until you answer the 2
open questions; /stop cancels the current turn."). The line says so before:
"This answers none of the open questions. Answer each on its card." With an
approval open beside a question for a secret it is "Sending this denies the
open question. A password or code goes on its card." The field on that card
shows what you type; the browser is told to keep, correct and capitalise
nothing in it. Sent as `/answer 14 …`, such an answer stands in the chat as
"/answer 14 (withheld)", from the moment you send it; so does one with
something else than a blank behind the number ("/answer 14.482135"), which
answers nothing. Where no open item has the number, it may be a part of the
secret: the chat has "/answer (withheld)" then. So may what follows a slip in
the command's name: "/anser 482135" is "/anser (withheld)". The page reads the number as harness does, zeros in
front too ("/answer 014 …"). It doesn't know harness's commands: while such a
question is open, "/undo 3" too reads "/undo (withheld)" until harness has
it. Once sent, the words stand nowhere on the page: the field on the card
has dots in their place, and so has the card's other copy (Needs you, the
chat) if something is typed there. If the reply is lost, the page asks
whether harness has them, and only when it hasn't can they be read again. As
soon as the question is closed, what was typed on its card is gone from both
copies, sent or not. It is never put in the browser's storage: after a
reload the field is empty, and if an answer on its way was lost, the card
says "The answer didn't reach harness." One sent as `/answer 14 …` from the
message field is back there after a reload when harness hasn't got it.
What is sent does what that line said, or nothing. When the page didn't know
yet that the question had closed, or that an approval had opened, the words
are back in the field with the reason: "Not sent: that question is closed.",
"Not sent: another question waits too. Answer it on its card.", "Not sent: a
question waits here. Read it first." For half a second from then the words
answer or deny nothing, and those of an answer aren't sent as a message
either. While an approval is open, Enter and Send also do nothing for half a
second once the page is loaded again, or harness is there again after it was
gone, or you signed in again. Words whose reply was lost, sent
again as they were, are still for the question they were for, and the line
says so while nothing else waits beside it; with more written under them they
are a message. When that question is closed, or another waits too, the line
says what the words do now: once it has said so for half a second, Enter
does that; before, they answer nothing. An app or another
page names what its words are for with `POST send`: `answers` or `denies` (the
item's number) and `created` (its time). Without them they are a message,
refused (409) while an approval waits in that conversation. harness checks
all of this but what was in view.
While anything runs, **Stop** beside Send does what `/stop` does: it stops
every run, background ones too, and a live session. A live session shows in
the top bar: the app and desktop it is on, until when, its last action, and
**Stop session**. A new reply is read
once, whole, to a screen reader (a polite live region); an item's message
there leaves out the chat's "(Reply with text …)" line, since the item has
its own field. A question is one message there, however long; once it is
closed the message is its text and how it closed, without "Allow this?
[15]" and without the lines on what its buttons would have added, with
Telegram connected too. With Telegram off, harness says so in main the first time it
starts that way, not at every start (`state/said-at-start`).
The **Deep research** switch at the chat's head shows whether the agent may
offer a research run in that conversation, and sends `/deep on` or `/deep
off` there when pressed (docs/research.md); each run is still asked. A
command sent by one of the desk's own controls (this switch, Stop, a live
session's "Stop session") is answered in the chat and not shown there as
your message (`POST send` with `"control":true`); typed by you, it is.

**The floating window** (the Windows desk app, `[desk] float`): a small
window on top of the others with the portrait, the state and the first
open item; see docs/desk-app.md. Closed by its own button or Alt+F4 while
harness can't save that, it stays closed on this page and the desk says
"Not changed: …". harness still has it on: once the page is loaded anew it
is open again.

**Needs you** lists every open item, urgent ones first, then the oldest;
**Conversations** lists a new one as soon as it begins, on whatever channel.
It has a dot for news since you last opened one on the desk
(`state/desk-seen`); **Lately** is the topics' cards' own lines, kept over
a restart except those of a private conversation.

**Settings** (the sliders) has six tabs:

- **Appearance:** the theme, and the portrait's size (large above the
  chat, or small in the corner).
- **Personality:** which personality answers (Alfie unless you choose
  another; [Persona](agents.md#persona)), its name, how it addresses you, its language,
  your own words, and the portrait (Avatar packs, below; your own photo is
  JPEG or PNG, up to 10 MB, with the line "This is me, someone who agreed,
  or a made-up character." ticked first, and stays in `avatars/NAME/`).
  A one-line field is saved when you leave it or press Enter; Escape
  drops the edit and saves nothing. One harness refused stays in its
  field, with Escape as with Close (typed back to what it was, too), and
  Enter sends it again. No field cuts what is typed or
  pasted: over 40 letters the limit is said under the name and how it
  addresses you, and harness's own answer comes with the refusal. Your
  own words are several lines, so
  they have **Save words**, and Settings stays open over words that are
  not saved until you save or discard them; closed while they are being
  saved, it closes once harness has taken them. After a reload of the
  page they stand there again, not saved. A change harness refused
  is said at its setting; a
  sentence too long for the room there is cut, with "Show all". Until it
  was in view for a second, with nothing over it (what "Show all" holds
  back isn't waited for), its tab is marked, and
  with Settings closed the line under the chat names one such change and
  how many more there are ("Not saved: … 1 more in Settings."); it follows
  as they are read or saved, until none is left. If harness was only
  away, "Not saved." (or a change's "Not undone") stays without the
  reason: at a field until it is saved, elsewhere until you have seen it
  since harness is back, or tried again. A refused choice's sentence goes
  once harness has that value after all, set elsewhere; with another value
  than before, once you have seen it. A photo refused after "Your own
  portrait" was folded opens it. A
  personality's portrait is a change of its own, asked for once harness
  has taken the personality (by the next desk in the tab, when the page
  was left before that): refused, that is said under Portrait, and the
  personality stays chosen.
- **Voice:** reading replies aloud, and whether the microphone is on.
- **Connectors:** harness's directory of services
  ([MCP and connectors](mcp-and-connectors.md)), with your own
  `connectors.ini` over it, and a filter. Each entry says whether it is
  set up here (in mcp.ini, signed in, its token stored) and the command
  that changes that: `harness connect NAME` to turn it on, `harness
  disconnect NAME` to turn it off. Of one that takes no registration it
  says that `harness connect NAME` names what it needs, a client of your
  own. The connected are listed first, both parts by title. None is used
  until you connect it, and the tab only shows them: connecting stays on
  the computer harness runs on. An open list is read again when you come
  back to the window and when harness's facts change: what is in view stays
  where it is, an open explanation and the filter being typed in first of
  all, and an answer that is the same draws nothing.
  `GET /desk/api/connectors` is the list.
- **Changes:** what the agent changed about its own setup with its
  tools, newest first ([Self-change](self-change.md)): each row with
  its number and time ("Change 14 · 8 Dec 14:02") over what happened and
  how it was allowed ("main added trigger btc (you allowed it)."). Where
  harness can put things back exactly there is an Undo; a second click
  confirms, from half a second after the question ("Press again to
  undo."; Escape lets it go). Where the button is moved then by anything
  but your own scroll, a new size of the window say, that half second
  counts anew. The row says "Undoing…" until harness has
  answered, also in a list opened again meanwhile, and then what came of
  it, in the line of number and time: when it was undone, or "Not undone"
  and why, cut to one line with "Show all" where the row has no room for
  all of it. The change's own words stand. The row keeps
  its height then, so no other row moves; undone, its words have the
  button's room, and a narrow window breaks the line of number and times
  between them, inside one only where it doesn't fit whole. A day of
  another year, more than 180 days ago, has its year ("19 Nov 2025
  18:20"). An open list is read again as that of Connectors is, but never
  while an Undo is on its way: a change undone elsewhere (`/change undo N`
  in the chat) says so in its row, and a row that is new or has moved takes
  no press for its first half second. What was written is not on the page:
  `/change N` in the chat shows it, masked.
  `GET /desk/api/changes` is the newest 100; `POST /desk/api/change-undo`
  with `{"n":N}` is `/change undo N`.
- **System:** the provider and the three models (the agent's, the
  helpers', memory's), written to `[model]` in `config.ini` and in use at
  once; while something runs, harness applies them by itself when it ends.
  Quiet hours, as `/quiet` sets them (empty is off); the version, the
  data folder and the workspace folder. A provider
  whose key isn't stored or whose address isn't set says so (`key` and
  `address` of its line in `GET /desk/api/state`); keys go in with
  `harness secret add`.
  Mail, calendar and new providers stay in `/setup` and `config.ini`.

When the control with the keyboard's focus goes (Model and Voice, once
harness says that replies aren't read aloud; "Show all", once its sentence
fits; a portrait that is gone), the focus goes to the one above it in the
same tab. In a list of changes loaded anew it stays with its change: on
Undo, else on the line of number and time. A field with an edit that isn't
saved stays.

An option chosen with the arrow keys (the theme, a personality, a
portrait, or a provider in its list) is saved 0.6 s after the last arrow,
and at once with Enter, when you leave it or when Settings closes; among
the buttons Space saves at once too. An option that was only passed is
never sent, and going back to the one harness has sends nothing. The theme
shows at once.

Choosing a provider in System brings its models with it, in the same
change: the ones last used with it on this page, else its usual ones. A
helpers' or memory's model that isn't set stays so, and one that names its
provider itself (`omnigate:claude-haiku`) stays. Where harness knows no
usual model the one before stays, and the line under it says whose it is
("This model was set for Anthropic.") until it is changed; the page
remembers that only while it is open. A change that waits for a run to end
says so under the field you changed: "Saved. It applies when the work
under way ends." A model typed while a change of the provider is on its way
is sent after it. If harness refuses that change, the model isn't sent: it
stays in its field with "Not saved: the provider wasn't changed." With
Settings closed, the line under the chat says why the provider wasn't. The
same goes for the model and the voice under Voice.

Until harness's facts have loaded once, Personality, Voice and System say
"Loading…", or why they didn't load, with "Try again".

The personality's name stands on the avatar's card and on its replies in
the chat (without one the card shows none, and the replies say "Gweyn
Harness"). `POST /desk/api/personality` takes
any of `personality`, `name`, `address`, `language` and `words` and writes
`persona.md`.

```ini
[desk]
echo = on            ; a quiet echo in Telegram of what you type on the desk
avatar = butler      ; a folder in avatars/, or none
speak = off          ; off, browser, openai, gemini, or a [provider NAME] with api = openai or gemini
; speak_model =      ; that provider's model and voice; unset: its kind's default
; speak_voice =
; hold_to_talk = control+option+space   ; the Mac desk app: held to talk in a live session
```

### Speech

Replies in the conversation the desk shows are read aloud once (a long one
its first two sentences, then "The rest is on screen."); urgent alerts are
always read while the desk is open and not muted; in quiet hours only
they are. With Off, nothing is read, urgent alerts included: chosen here or
in another window, it ends the reply being read and drops the ones waiting,
as Mute does. While one is read the card's button is "Stop reading", which
ends that reply only; afterwards it is "Play the reply", which reads the
last one again. A reply that couldn't be read aloud says why over the chat's
foot, above the message field. With no avatar chosen the
replies are read all the same, by the voice alone.

`[desk] speak` picks the voice:

- `off`, the default;
- `browser`: the system's own voices, on this computer and free; not on
  Linux, whose web view has none;
- the name of a provider that can speak. harness fetches the audio with
  that provider's key, so the key never reaches the page.

Two presets need only a stored key:

| `speak =` | Format | Address | Key sent as | Key's secret | Model, voice when unset |
|---|---|---|---|---|---|
| `openai` | OpenAI's `POST {url}/audio/speech`, MP3 back | `https://api.openai.com/v1` | `Authorization: Bearer` | `openai` | `tts-1`, `alloy` |
| `gemini` | Gemini's `POST {url}/models/MODEL:generateContent`, audio out, a prebuilt voice | `https://generativelanguage.googleapis.com/v1beta` | `x-goog-api-key` | `gemini` | `gemini-3.8-flash-lite-tts`, `Schedar` |

```ini
[desk]
speak = gemini
; speak_model = gemini-3.8-flash-tts
; speak_voice = Charon
```

Then `harness secret add gemini` (a key from Google AI Studio) and
`/reload`, or choose it in the desk's settings. An older `harness init`
wrote `speak_model = tts-1` and `speak_voice = alloy`: those two count as
unset for a Gemini-format voice, so it gets its own defaults.

Any `[provider NAME]` with `api = openai` or `api = gemini` can speak too,
with the lines providers take (Models and providers): `url`, `key`,
`auth` and `header`. That covers your own key, a proxy, a gateway, or a
speech server on this computer:

```ini
[provider gemini-proxy]          ; Gemini's format through your own proxy
api = gemini
url = https://gemini-proxy.example.com/v1beta
auth = bearer                    ; the proxy takes a bearer token
key = gemini-proxy

[provider litellm]               ; a gateway: LiteLLM's proxy, OpenAI's format
api = openai
url = http://127.0.0.1:4000/v1
key = litellm

[provider kokoro]                ; a speech server on this computer
api = openai
url = http://127.0.0.1:8880/v1
auth = none

[desk]
speak = litellm
speak_model = tts                ; the model name the gateway routes
```

A chat preset (`openrouter`, `opencode`) isn't a voice unless its section
says `api = openai` itself. `api = gemini` is for speech only for now.

**Model and voice.** `speak_model` and `speak_voice` are the chosen
provider's; unset, its kind's default (the table). The desk's settings
show both, the defaults greyed in, and write what you type to config.ini.
Choosing a provider of another kind there clears them. By hand, change or
delete them when you switch kinds (an older init's `tts-1` and `alloy` are
ignored for Gemini's format). Gemini has
30 prebuilt voices (Kore, Charon, Schedar, Sulafat, …; Google's speech
generation docs list them); `Schedar` is even and unhurried, for the
butler.

**The defaults were checked on 2026-11-25.** Speech models are renamed and
retired:

- Gemini: `gemini-3.8-flash-lite-tts` and `gemini-3.8-flash-tts`; the
  older `gemini-3.1-flash-tts-preview` and `gemini-2.5-pro-preview-tts`
  still answer.
- OpenAI marks `tts-1`, `tts-1-hd` and `gpt-4o-mini-tts` deprecated and
  shuts them down on 2027-01-06. After that the `openai` preset's speech
  stops until harness changes; a gateway or a local server keeps working.

**Gemini's free tier.** On Gemini's free tier, Google may use the spoken
text to improve its products. A key on a paid plan keeps it out. harness
can't tell which tier a key is on, so the desk says this whenever a
Gemini-format provider is chosen.

**What the page gets.** `POST /desk/api/speech` answers with the audio:
MP3 (`audio/mpeg`) from OpenAI's format; WAV (`audio/wav`) from Gemini's.
Gemini 3.8 sends WAV, passed on as it is; older Gemini models send raw
16-bit PCM (`audio/L16;codec=pcm;rate=24000`), which harness wraps in a
WAV header (mono, 16-bit, the rate the type names, else 24 kHz). The
avatar plays either and moves the mouth with it.

**When it fails**, the line over the chat's foot names the provider: its key
refused (401, 403), its budget used up (402), rate limited (429), the
request refused with its message (400), or no audio in its answer (with
Google's reason when it gave one).

### The desk's paths

For the desk apps (harness's side, on the app server's port):

- `GET /alive`: 200 and the word `harness` while harness runs.
- `GET /`: 303 to `/desk`; without a session the same page as `/desk`'s.
- `GET /enter?code=CODE`: 303 to `/desk` with the session cookie, or 403.
- `/desk` (the page), `/desk/static/F` (its files, in the binary),
  `/desk/avatars/NAME/F` (`avatars/`), `/desk/assets/P` (the fit's
  files, from the first `desk-assets/` that has P: see Fitting),
  `/desk/apps/NAME` (an app in its frame); the files of
  `avatars/` and `desk-assets/` up to 20 MB, kept by the web view for a
  day.
- `/desk/api/…`, the session's only and never a framed app's: `GET state`,
  `GET history?conv=`, `GET events?after=N&wait=25`, `POST send`,
  `POST answer`, `POST seen`, `POST settings`, `POST voice?conv=` and
  `POST upload?avatar=&part=&consent=yes` (10 MB), `POST speech`,
  `GET connectors`, `GET changes`, `POST change-undo`, `POST system`. A
  lost session answers 401 `{"error":"signed out"}`; a page of the desk's
  asked for without one is 401 "Signed out", and what a page loads gets
  that page's sentence as plain text.
- Every answer of `/desk/api/` but the 401 names in `x-harness-built` the
  version of the pages harness serves: 16 characters made at the start from
  the names and bytes of the page files in the program, so two builds of one
  release differ. `/desk` and `/desk/float` have the version they were served
  with in `<meta name="built">`, and an app's page in `data-built` of its
  `shell.js`. A page that finds the two differ says "harness was updated.".
- `POST answer` names the item by its number and its `created`. Another
  item can have the number when harness was started on an empty or restored
  folder while a page stayed open: such an answer is for no item
  (`"took":"unknown"`) and does nothing. Without `created` the number
  alone counts.
- `POST settings` (the portrait, the voice, its model): written and in use
  at once, whatever harness is doing. `POST system` (the provider, the
  models, quiet hours): `{"ok":true}`, and `{"ok":true,"waits":true}` when
  the provider or a model is written and waits for a run to end. In
  `GET state`, `settings.system` has the written ones and `waits`, and for
  each provider its usual `model`, `worker_model` and `memory_model` (""
  when harness knows none).
- The page tells the app `{"badge": N}`, `{"attention": "urgent"}` and
  `{"reenter": true}` through `window.webkit.messageHandlers.harness` or
  `window.chrome.webview`.

## Avatar packs

The desk's avatar is a live 3D head: a portrait projected onto a rigged
head with the 52 standard (ARKit) expression shapes, so it blinks, looks
about, breathes, nods, smiles and moves its mouth with the voice. An
avatar is a folder, `avatars/NAME/` in the data folder, with `avatar.ini`
naming its files:

| Key | File |
|---|---|
| `still` | the portrait: eyes open, facing the camera, mouth closed (JPEG or PNG) |
| `closed` | optional: the same portrait with the eyes closed, nothing else changed |
| `head` | the fitted head, `head.bin` |
| `eyes` | the eyes' texture, `eyes.png` |
| `eyemask` | where the eyes-closed portrait blends in, `eyemask.png` |

```ini
# avatars/butler/avatar.ini
[avatar]
still = still.jpg
closed = closed.jpg
head = head.bin
eyes = eyes.png
eyemask = eyemask.png
```

The keys sit in an `[avatar]` section (as the desk's upload writes it);
other sections are refused by `avatar check` and skipped by the desk.
Values are file names in the pack's own folder. `head`, `eyes` and
`eyemask` come together: a pack with only a still hasn't been fitted yet,
and the desk shows the still, breathing, and offers to fit it. The desk
serves pack files up to 20 MB each.

### Fitting

The desk fits a portrait itself, in its window, in a few seconds: it
finds the face's landmarks (MediaPipe's face landmarker), maps a neutral
base head onto them and carries every expression shape along. It refuses
a photo with the reason, and a refused photo isn't saved: the page keeps a
new portrait to itself until the fit takes it, then uploads the portrait
and what was fitted to it. A new portrait for a name that has one replaces
it, and harness drops the head, the eyes and the eyes-closed version made
for the one before (`POST upload?part=still`); the page says so under the
name before you press **Upload** ("NAME is there already: Upload replaces
it."). After a refusal **Fit again** tries the same photo once more. When
harness doesn't answer while a photo is fitted, that is what is said, not
that the fit's files are missing.

| Check | Message |
|---|---|
| no face found | No face found. Use a clear photo of one face. |
| more than one face | There's more than one face. Use a photo of one person. |
| turned more than 8° | The face is turned. Use a photo facing the camera. |
| mouth open | The mouth is open. Use a photo with the mouth closed. |
| eyes closed | The eyes are closed. Use a photo with the eyes open; add an eyes-closed version after. |
| face under 250 px wide | The face is too small. Use a larger photo. |

and warns without refusing: a face under 500 px wide ("This will look
soft. A larger photo looks sharper."), a photo taller than wide ("A photo
wider than tall fills the window; this one leaves bands at the sides.").

The fit needs its files: MediaPipe tasks-vision 0.10.14 and its face
landmarker model (Apache 2.0), and the base head, `base-head.bin`.
harness's release archives hold them in `desk-assets/` beside the
binary, with MediaPipe's licence (`LICENSE-mediapipe.txt`), the
libraries its WebAssembly links (`THIRD-PARTY-mediapipe.txt`), the base
head's notice (`base-head-NOTICE.txt`) and a `NOTICE.txt` naming each
file. harness serves each file from the first
of these that has it:

1. `desk-assets/` beside harness's binary;
2. `../Resources/desk-assets/` from the binary, when it is in an app
   bundle's `Contents/MacOS/`;
3. the data folder's `desk-assets/`.

What harness ships comes first: the fit's script runs in the desk's own
page, so a file put in the data folder never stands in for a shipped one.

Without them the desk's Settings says "The fit files aren't installed.",
names the data folder's `desk-assets/`, and turns the upload off. Built
from source, `sh tools/fetch-desk-assets.sh DATA/desk-assets` fetches
MediaPipe's files and checks each by SHA-256; copy
`desk-assets/base-head.bin` from the repository beside them.
`sh scripts/pack-desk-assets.sh DEST` makes the release's folder (the
release job runs it, and CI's desk jobs).

The base head is in this repository, `desk-assets/base-head.bin` (3.3 MB),
made from USC ICT's ICT-FaceKit (MIT; its notice and how the file was made
are in `desk-assets/base-head-NOTICE.txt`): ICT's neutral head with its face, the back
of its head and its mouth's inside (no neck, no ears: the portrait's own
pixels carry those), simplified to 4,500 vertices, its expressions mapped
onto the 52 ARKit shapes, its real teeth, gums and tongue, and the 478
landmarks found on it. `node tools/make-base-head.mjs DATA OUT` makes it
again from ICT-FaceKit's files at a pinned commit (tools/README); the
result is the same file, byte for byte. A fitted head is about 3.3 MB.
A data folder that still has an older `desk-assets/base-head.bin` (one made
from Face Cap before 2026-11-25) fits on that one: copy this one over it.
A head fitted on this base names it (`"base": "ICT-FaceKit"` in its
header).

With no portrait chosen, or its pack not there, the desk's stage shows the
outline of a head and shoulders and Add a portrait, which opens Settings
at Your own portrait.

### What the desk's page needs

The avatar module (`src/desk/avatar.js`) and the fit (`src/desk/fit.js`)
run under the desk's Content-Security-Policy with every load on harness's
own server. They need, besides `'self'`:

- `script-src 'wasm-unsafe-eval'`: the face landmarker is WebAssembly
  (without it the fit can't start). No `'unsafe-eval'`, no `'unsafe-inline'`,
  no worker. The landmarker adds a `<script src>` for its loader
  (`/desk/assets/mediapipe/wasm/…`, same origin) to the page's body.
- `img-src blob:`: images are decoded from fetched bytes (a pack's files,
  an uploaded File) through `blob:` URLs.
- `.wasm` served as `application/wasm` and `.mjs` as `text/javascript`
  (else a slower fallback with a console error).

Pack files are fetched with `no-cache`, so a refit shows at once while the
server's `Cache-Control: private, max-age=86400` and ETag keep reloads
cheap. The fit records the still's SHA-256 in the head: the desk saves as
the still exactly the bytes it gave the fit (re-encoding it, or stripping
its EXIF, makes the head read as fitted to another photo, and the still
shows instead).

### An eyes-closed version

The avatar rests with its eyes closed, and a blink lands on the
eyes-closed portrait, so adding one is recommended. Make it with an image
tool (any that edits a photo from a prompt): give it the portrait and ask
"Close the eyes. Change nothing else." It's one image edit, not a video.
It must line up with the portrait: the landmarks outside the eyes may
move 12 px at most, else "This eyes-closed photo doesn't line up with the
portrait. Change only the eyes." Without one, the closed eyes are drawn in
the skin's own tone. It belongs to the portrait it was fitted with: it is
added to a portrait that is there already, checked against that one's own
photo, and a new front photo starts without one.

### Checking a pack

`harness avatar check NAME` checks `avatars/NAME/`: `avatar.ini`, each
file's type by its first bytes and its size, that the eyes-closed photo
and the head match the still's size (as shown, a phone photo's rotation
applied) and that the head was fitted to these very bytes, and the head
file's header: its version, its vertex count, the
52 shapes, and that every array lies inside the file. It exits 0 when the
pack is good, 1 with the problems listed.

### The head file

`head.bin`, format version 1: 8 bytes `\x89HEAD\r\n\x1a`, a 32-bit
little-endian version (1), a 32-bit little-endian header length (a
multiple of 4), the header as JSON padded with spaces, then the arrays.
The header's `arrays` maps each name to `[TYPE, OFFSET, COUNT]` (`f32`,
`i16`, `u16`, `u32` or `u8`; the offset from the arrays' start, a
multiple of 4; the count in values). A fitted head (`"kind": "head"`)
has `vertices`, `image` (the still's width and height), `still` (its
bytes and SHA-256, when the fit had them), `shapes` and `shapeScale`,
the photo's `face`, `mouth` and `eyes` (outlines, irises, reflections,
lid tones) and `eyeCrop`; its arrays are `head.pos`,
`head.nrm`, `head.uv`, `head.uvC` (the eyes-closed projection),
`head.idx`, a `shape.NAME.pos` and `shape.NAME.nrm` per shape (16-bit,
scaled by `shapeScale`), `teeth.pos` and `teeth.idx`. Coordinates are
the photo's pixels, x right, y up. A head fitted on the ICT-FaceKit base
also has `teeth.jaw` (f32, each mouth part's motion as the jaw opens),
`teeth.show` (f32, the upper teeth's 2 mm down as the lips part; shut lips
hide them), `teeth.kind` (u8: 0 a tooth, 1 gums or tongue) and `head.part` (u8: 1 the
mouth's inside), and `base` names the base it was fitted on; a head
without them (fitted on an older base) still draws, with its teeth as
before. The base head is the same container with `"kind": "base"`, the
model's own units (cm), and the 478 landmarks.

### What isn't shipped yet

The built-in butler (its portraits and its fitted files) isn't in the
repository or the release yet: the portraits' licensing isn't cleared. The
base head is (above), so fitting your own portrait works wherever the
desk's assets are installed.
