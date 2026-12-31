# Changelog

What each release of Gweyn Harness changed, newest first. The packages
are on the [releases page](https://github.com/Legatia/zigworks/releases)
under `harness-vVERSION`.

## 0.5.2 (not released yet)

### A small model on your own computer

- `[provider NAME] small = on` is for models that run at home: a message
  starts with a short list of the usual actions, the model picks one, and
  fills in that action's few fields alone. When it isn't clear which you
  mean, it asks. What the list doesn't have goes on with every tool. Off
  by default (docs/models.md). It starts from what a person types or says,
  never from a forwarded message, mail, an app or a schedule. An action
  picked from the list never writes over a file, and when it puts your own
  words into a new one, the answer says which. "Zosia can't have nuts. Save
  that to zosia.md" goes into that file. When you ask for several steps with
  files and the model opens none, it asks what to do first and doesn't make
  up a result. When your message names two or more files that are there
  ("Compare plan.md with budget.md"), harness opens them itself and the
  answer comes from their text; one that wasn't opened is named after the
  answer. A file's name may have spaces in it ("trip notes.md": the
  longest name that has a file is the one meant) or stand in quotes (then
  it is that name or none). A new file whose name ends in the name of one
  that is there ("old notes.md" beside notes.md) needs the quotes:
  without them it asks for them and writes nothing. Where the model would
  have answered without
  opening a file you named ("Translate plan.md into Polish"), harness
  opens it first. "Read plan.md, then write a short version to short.md":
  the model says which of the two gets the new text, harness reads the
  other and then asks for the write with its text; if the file isn't
  there afterwards, it says "short.md was not written." whatever the
  answer says. If the file it was to be made from isn't there ("Copy
  gone.md to plan.md"), nothing is written and it says "There is no
  gone.md." A copy has the file's own text, empty lines included, and
  the answer is written from an outcome that says it is an exact copy;
  a file with lines that begin with ">" is copied the same way. Of a
  longer file only the beginning fits the request, and you read "Only the
  beginning of big.md was read." after anything made from it. A file too
  long to be read in one piece is not copied, and the answer says so.
  "Rename plan.md to trip.md" is no longer filled in as a new file with
  made-up words: the answer says that it can't rename (where no tool of
  your own is offered and none of an MCP server that isn't part of
  harness; where one is, the model has every tool for it, and what it
  writes goes beside a file that is there). A renaming that names no file
  that is there ("Rename my plan to trip.md") still is. A translation or
  a comparison of files you named is given as the answer, and of a name
  that has no file it says "There is no gone.md." "Hello", thanks and a
  goodbye get a short answer of their own, but not after a question of
  the assistant's: "Yes, thanks" answers that.

### The computer harness runs on

- `harness run` keeps the computer from going to sleep by itself while the
  agent works, and for the whole of a brief (`[computer] awake`, on by
  default; Windows and macOS). The screen may still go dark, and putting
  it to sleep yourself still works.
- `[computer] wake = on` wakes the computer a minute before the next set
  time of a brief, a schedule or a read in triggers.ini, and the log says
  for when. Off by default, Windows only, and not yet tried on a
  computer that is really asleep.
- A server inside harness, `computer`, reads the computer: free disk space,
  free memory, the Wi-Fi signal, how long it has run, and on Linux the
  temperature and a Raspberry Pi's word on its power supply. A trigger
  (`mcp = computer/attention`) tells you once when a disk is nearly full,
  a restart waits, it is too hot, its power is too weak or its disks
  could not be read. It needs no rule: the server only reads.
- `harness doctor` has two more lines, `Computer` and `Sleep`
  (docs/computer.md).

### Clearer words

- A message harness never answered, because it stopped or was ended, says so
  under it in the desk's chat after the restart: "Not answered: harness
  stopped.", or "Not answered: harness stopped before you answered." where a
  question was open. It stood there without a word. A message that still
  waited in line stays in the chat too, with the same line; it was gone.
- The desk waits for no channel. An answer stands there at once, also while
  Telegram can't be reached, and the line under it says so: "The answer is
  not delivered to Telegram yet." while harness still sends it again, else
  "The answer was not delivered to Telegram." So does its card under Needs
  you. `/inbox` typed on the desk had no answer there at all until Telegram
  had taken it. Dropped, it says so at once; it did after a restart. A
  channel that hangs holds up no other, no urgent alert nor who is told of it
  next, no reminder for more than 15 seconds and no stop. "Send again" on the desk says "Sending to Telegram."; `/overview`, `/card` and
  what `/setup` asks stand there at once too.
- A channel that asks to wait (Telegram's "Too Many Requests") holds up no
  turn. The next message on the desk is answered at once; it stood in line
  until the answer before it had got through. What goes to that chat follows
  in its order when the wait is over.
- "Send again" that fails says why in one line, under the answer and on its
  card: "Still not delivered to Telegram: it answers with an error." (or: it
  can't be reached, it asked to wait, it was not sent). It was a message of its own, with
  the item's number and an error's name in it, and it stayed when the answer
  got through. The line goes with that.
- A notice of an upgrade that a change made on the desk brings up is sent
  again when Telegram didn't take it. It was said to be sent, and lost.
- A question Telegram didn't take is answered on the desk, where it says "Not
  delivered to Telegram.": with a desk page open the run waits for you. It
  went on without an answer at once, also when you had just answered it on
  the desk.
- `/trigger`, a change of the settings and the desk no longer wait while
  Telegram takes its time with a notice, a promise past its time or a paused
  goal, or with the message of an item that closes to make room for a new
  one. Nor does a `/setup` wait while Telegram takes its time with what
  another one says, or a change of the settings with an upgrade's notice.
- A `/setup home` or `/setup calendar` with its program's path in
  config.ini no longer fails when the settings are reloaded while it reads.
- [Looks right] writes only what its own message showed. Tapped while a
  second `/setup home` or `/setup calendar` was still being read, it wrote
  that one's file, which you hadn't seen. Turn on of a routine whose times or
  devices changed since it was offered writes nothing and offers it again.
- Of two `/setup home` (or `/setup calendar`) sent one after the other, the
  first ends with "A newer /setup home took its place." It could finish last and
  ask about its address in place of the second's.
- A message that answered an open question (it denies the call, the agent
  goes on with your words) stays in the desk's chat after a restart, and
  `/history` finds it. It was gone. In a private conversation its words were
  in the log, in the line of the denied call; they are not any more. Nor are
  they in `state/inbox`, whose file had them until the run read them, and
  words sent after `/private on` are private whatever question they answer.
  So are the words with which you answer another conversation's question from a
  private one (`/answer 3 ...`): only the run that asked gets them. They were
  in `state/inbox`, in the log's lines of the question, the denied call and
  a workflow's step, and in the file of the conversation that asked
  (`state/contexts`), which says now only that you denied the call or answered.
- Words you sent while several questions waited stay in the desk's chat after
  a restart, with harness's "Several questions wait here (1, 2): ...". They
  were gone.
- A message you forwarded is never shown on the desk as yours. One from
  WhatsApp was, and any after a restart. One that harness never answered has
  the line "A forwarded message was not answered: harness stopped." there.
- The receipt of a download or fetch that was led to another host, which you
  answered in words, has its decision again. It had none, or the other
  host's.
- "You in Telegram" and "You in the terminal" over a message on the desk
  stay after a restart; they became "You".
- An answer that got through later, sent again by harness or with "Send
  again", is still in the desk's chat after a restart. It was gone.
- What harness answered itself is still in the desk's chat after a restart:
  an error, "Stopped at the step limit (20). Say continue to go on.", "The
  model gave an empty answer.", or that a rule stopped the answer. The
  message stood there without a word. "Changed 1 file in notes/." stands
  behind it, and so does a schedule's or trigger's "[check] Step limit
  reached for this turn.". In the log it is a line of kind `send` with
  `after` and no `text`; `harness log session` shows it.
- "Stopped." stands under a message you stopped after a restart too. It had
  nothing under it.
- A run you stop says what it had changed, as every other end does: "Stopped."
  with "Changed 1 file in notes/." and its Undo button. One that harness's own
  stop ended says it in the desk's chat after the next start, behind "Not
  answered: harness stopped."; a task's or trigger's run has the line
  "[check] Not finished: harness stopped." there. They said nothing of it.
- A run that was going when harness was killed or the power went says why
  Undo can't take its changes back: "Can't be undone: harness stopped before
  it kept what the run changed.", with the `/restore notes 12` that puts the
  whole folder back as it was before the run, and that time. It said "Too old
  to undo". After the next start the desk's chat says where such a run may have
  changed files, a helper's work among it. What you change there later isn't
  put down to it, and a folder that isn't there at that start (a volume not
  mounted yet) is looked at again at the next.
- `/changes`, `/restore`, `harness snapshot changes` and `harness snapshot
  restore` take a folder with a space in its name: `/restore my notes 3`.
  They answered with their usage.
- `/snapshot` takes one too: `/snapshot my notes` said "No folder my in the
  workspace." It takes the most words that name a folder there is; the rest
  is the label. All four take the name in quotes (`/snapshot "my notes"
  now`) or with a backslash before the blank.
- `/restore`, `/changes` and `/snapshots` with a file or a folder inside one
  that keeps the snapshots say so: "notes/one has no snapshots of its own. It
  is in notes, which keeps them, and only the whole folder goes back:
  /restore notes 121." They said "No snapshot 121 of notes/one." A snapshot
  that doesn't have the file is not offered for it, and the answer says why:
  "Snapshot 1 of notes has no new.md: it was made later."
- `/restore` keeps the files in a folder that `skip` left out when the
  snapshot was taken, also where `skip` doesn't name it any more, and says how
  many: "2 files the snapshot had left out stay." It deleted them.
- `/undo` and `/restore` no longer delete the files on a drive that was mounted
  after the snapshot was taken, at the folder, over it or inside it. Undo says
  "it was not mounted before the run". A folder whose drive is gone is not
  written to either: "it is not mounted now".
- `/undo` takes back a rename that only changed capitals (`Foo.txt` to
  `foo.txt`) on macOS and Windows; the file was gone afterwards. The folder's
  old spelling comes back too, unless other files are in it.
- `/undo` takes back a file that became a folder, and a folder that became a
  file. It said those had changed since and left them. What you put into such a
  folder since stays.
- `/restore` no longer writes over a file that snapshots leave out now (a `skip`
  line added since, a file grown over 100 MiB): "Left as it is: cache/ (left out
  by skip now)." Its content of today was in no snapshot, so the restore
  couldn't be undone for it. Undo leaves such a file as it is too.
- Undo and `/restore` look at a database and its `-wal`, `-shm` and `-journal`
  files before the first of them goes back: when one was changed meanwhile, is
  locked, can't be deleted or has no kept copy any more, all of them stay. When
  one fails after another went back (a full disk, a file of another account, a
  damaged copy), the rest stays, the answer says so, and the `/restore` at its
  end puts all of them back as they stood.
- A snapshot sees a file that came in the place of another with the same size
  and modification time (`mv` or `cp -p` among the files of one archive or one
  checkout). It took it for unchanged and kept the old content under that name.
- `/undo`, `/restore` and `/snapshot` say "the disk is full", no longer
  "NoSpaceLeft".
- Undo and `/restore` write a file whole beside its place and then move it
  there. On a full disk they left half of it under its name ("Not put back:
  big2 (the disk is full)." beside a big2 cut off), and the next `/undo` took
  that half for a change of yours and left it. Now the file stays as it was,
  and the next `/undo RUN` puts it back once there is room. A file in a
  read-only folder is still put back, as before, and one that is still there
  keeps its owner and group, extended attributes and access list, on Windows
  its ACL, its attributes, its other streams and the time it was made. There
  one that a program has open for writing is "Not put back", or "Not removed"
  (in use or not allowed). Putting files back was tried on Windows 11 with
  NTFS; deleting them was not tried on Windows yet, and neither was with exFAT
  or FAT32, on a network share or on a full disk. Another name of it (a hard link)
  keeps what it had; it was written too. No file is written in place any more:
  one that a new file can't be like (another account's), and one in a folder
  that isn't yours to change, is "Not put back", with why.
- Undo and `/restore` put a file back with the permission bits it had (Linux,
  macOS): a key that only you could read (600) came back readable by everyone
  on the machine (644), a read-only file writable. A folder that is made
  again gets its bits too. While it is written the file is its owner's alone.
  Its group can be another than it was, and then others can get at it: see
  "Undo" in docs/folders-and-environments.md. A run that only changes a file's
  bits has changed it, and Undo takes that back. Snapshots taken before this
  version know the executable bit alone, as before.
- Undo and `/restore` reach every file and folder they write, delete or set
  the mode of from the kept folder itself, one folder at a time, and follow no
  symbolic link on the way (Linux, macOS). They looked first and then went by
  the path, so a command still running in the workspace could put a link in a
  folder's place in between.
- A snapshot reads no file through a symbolic link either: it goes into each
  folder from the one over it and reads each file from its folder. A command
  still running there could put a link to a folder outside in a folder's
  place while the snapshot was taken; the snapshot then kept the outside
  files as the folder's, and Undo or `/restore` wrote them into it.
- Undo and `/restore` leave a file that something else changed or made while
  they were at work: "Not put back: notes/b.md (changed while it was being put
  back; left as it is)." It was written over, or deleted when Undo was to
  remove it, and no snapshot had it. Harness looks once more right before it
  puts the old file in its place and right before it removes one; only what
  changes between that look and the next call is not seen. A kept copy that is
  damaged is not put back either, and an error in one folder no longer ends
  them without a word of what they did in the others.
- The clean-up after each run no longer deletes kept copies because a snapshot
  could not be read at that moment (too many files open, a disk's error). It
  took all that snapshot names for unused. Until it can be read no copy is
  deleted, also past `snapshot_mb`; the log and `harness doctor` name it.
- A snapshot names what it could not look at when it was taken (a file, or a
  folder whose entries could not be read, with all in it) as left out. It
  passed them over, so the next one took them for new, and an undo for files
  the run had made. When the kept folder itself can't be read, no snapshot is
  taken.
- Undo no longer removes a file because the snapshot before the run had left
  it out (a link then, a file it could not read or one over 100 MiB) and the
  one after it has it: "Left as it is: notes/big.bin (not in the snapshot
  taken before the run)." When the snapshot before the run had left out a
  database or one of its `-wal`, `-shm` and `-journal` files, all of them stay:
  it wrote the `-wal` back beside a database it had no copy of.
- Undo and `/restore` make a folder again that is gone, then put its files
  back. They put none back and said "Not put back: a.md (FileNotFound)." Where
  it can't be made: "the folder is gone and can't be made: not allowed".
- A run undone whole stays undone. After a later `/undo` of the run before it,
  a further one put its files back; it says "Run 42's changes are undone
  already." now, until a `/restore` takes the undo back, also one that was cut
  off after its first files.
- What an undone run had made no longer comes back with a later run's undo.
  Run 41 made a draft, run 42 removed it: Undo under run 41, then under run
  42, put the draft back, and no undo took it away again. The undo of run 42
  now says "notes/draft.md was made by run 41, which is undone; not put
  back." A file the undone run had changed goes back to what it was before
  that run. The other order was right already. A file made again after an
  undo, by you or by another run, is not the undone run's, whatever its
  words.
- A folder's "newest 50" snapshots are 50 versions of it now. Every run with
  a command took two snapshots of every folder that keeps them, changed or
  not, and each took a place: after 25 such runs (a schedule every 15
  minutes: six hours) a run that had changed files was "too old to undo",
  and `/snapshots` listed 50 rows "0 changed". A run that changed nothing
  in a folder now keeps none there, and the snapshot before a run stays as
  long as the one after it. The one an undo or a restore takes first takes no
  place either while that one changed nothing (a full disk).
- A file that undo or `/restore` was to delete and couldn't is "Not removed:
  notes/sub/made (in use or not allowed)." It was called "Not put back",
  as if a file of yours hadn't come back. The Log says "1 could not be
  removed".
- A schedule or trigger is read back with one full stop: "Added bins to
  triggers.ini: At 07:00, a run of main: Remind me to put the bins out." It
  had two where your words ended with one, and a stop behind "?", "!" and
  "…".
- The Log's line of a `/stop` that ended a command a killed harness had left
  says so ("Stop · 1 command from before harness stopped ended"). It said
  "Stop: nothing was running" above "Command ended".
- `harness stop`, Ctrl-C and a kill (SIGTERM) end a command that an app
  started, and wait for its end. On Linux and macOS it went on after harness.
  `/stop` ended it and said "Nothing was running.", as it did of a live
  session, a trigger's poll and a look for mail; it says that it stopped them
  now, and so does the Log.
- `/undo` and `/restore` wait for an app's command as for a run ("Not now: a
  run is going."). They went ahead while it was writing in the folder.
- Where a line of the Log says why, how a model call failed or how a run
  ended, an error is in words, no longer by the name the program has for it:
  "Not delivered · why: TelegramRefused" is "why: it answers with an error",
  as under the answer on the desk, "failed: RateLimited" is "failed: asked to
  wait". One without words of its own is "it failed", with its name at the
  end of the line ("error name: ..."). `harness log runs` and `log session`
  say the same. A sentence that was written with such a name in it stays as
  it is. The log's lines of a message that did not get through are written in
  words now, and so is what the agent is told of it.
- A failed model call is told in words: "Model call failed: the provider
  answers with an error (...)", not "Model call failed: Upstream ...". So is a
  turn that ended in an error: "Something went wrong: the disk is full."
- The line under an answer its channel didn't take says when harness sends
  it again: "The answer is not delivered to Telegram yet; harness sends it
  again at 14:07." It said "yet." and no more, also for the two hours
  between late tries. Where nothing sends it again and it waits in the
  inbox: "The answer was not delivered to Telegram. Send again under Needs
  you sends it."
- A run that harness's own stopping ended (`harness stop`, a logout, an
  update) is no longer "stopped by the owner" in the Log: its row and last
  line say "Stopped: harness stopped.", its command's output "[harness
  stopped]", as the desk says "Not answered: harness stopped." It had the
  same two lines as a run you stopped.
- "Nothing more of run 41 was undone." says "more" only where some of it was
  undone before.
- Undo says "notes/e is a link now; not undone." of a file a run put a symbolic
  link in the place of, with the `/restore` that puts the whole folder back, no
  longer "changed since".
- `/undo` of a run harness was killed in says "Not known what run 42 changed: no
  snapshot was taken after it." where its folders were found as before it, as
  the log does, with the `/restore` that puts them back. It said that the run
  had changed no files.
- A `/restore` that changed nothing no longer names a `/restore` that undoes
  it.
- Apply, for a run in a copy, names the files it wrote over or removed that
  the snapshot taken first doesn't hold ("Not in the snapshot taken first:
  big.txt."), and says so when no snapshot was taken, and why.
- A command gets the value its folder's `vars` secret has now: one changed
  with `harness secret add` counted only after a restart.
- An undo's line in the log says too how many files were undone already, have no
  copy kept or could not be put back, how many folders were not undone and
  why. A number that is 0 isn't in it.
- A run that no snapshot could be taken before says so: "Can't be undone: no
  snapshot was taken before the run (over 20000 files)."; after a kill the
  desk's chat says where it may have changed files. `/undo` said "too old
  to undo, or it changed no folder that keeps snapshots", the chat nothing. A full disk is
  called that, where the words had "NoSpaceLeft".
- The log has a line at the next start for each run harness was killed in, with
  the run's number: "Cut off: harness stopped.", and the `/restore` that puts
  its folder back. Such a run had no end there. A task's, trigger's,
  workflow's or helper's run that ends in an error has its last line now, with
  the error.
- A run's command that goes on after harness was killed (Linux, macOS) is
  said in the chat at the next start: "Its command `sleep 25` is still going;
  /stop ends it." `/status` counts it, `/undo` and `/restore` of its folder
  say so too. `/stop` said "Nothing was running." and left it. One that
  harness was started from is told and left alone.
- `/undo` without a number no longer passes over a run that can't be undone:
  "Run 16 can't be undone: harness stopped before it kept what the run
  changed.", with its `/restore`, and "/undo 14 takes back the run before
  it." It took back that earlier run without a word of the newer one.
- A waiting message you edit after `/private on` stays private when `/private
  off` comes before its turn. Its new words were in the log.
- A conversation that begins in Telegram or another channel is listed on an
  open desk at once, with its dot. It came with the next reload.
- "Waiting on you in House: ..." in Main says how it was answered on the
  desk too ("Answered: Yes, 10:07"), as in Telegram. It kept its buttons
  there.
- A schedule's or trigger's line at a limit or an error that is sent later
  still says what the run changed.
- A question you answer in words is a card in the desk's chat too, with a
  field and "Answer", and shows its outcome when it closes. It was plain
  text that asked for a reply the desk has no way to give.
- What you type in the desk's message field answers the open question in
  words, and the line over the field says so before: "Sending this answers
  the open question." It was queued behind the run that waited for it. A
  question that asks for a secret ("What is the Wi-Fi password?", "Das
  Routerkennwort?") is answered on its card only. With several such
  questions open the line says that a message answers none of them, and
  beside an approval that a password or code goes on its card.
- What the desk's message field sends does what the line over it said, or
  nothing: words for a question that closed in the meantime, or sent as an
  approval opened, are back in the field ("Not sent: a question waits
  here. Read it first."). They were a message, or denied the approval unseen.
  For half a second after "Not sent", whatever the reason, and once harness
  is there again after it was gone, a second Enter answers or denies nothing.
  After a lost reply the line says at once what the words, back in the
  field, still answer; with more written under them they are a message.
  Is that question closed by then, they do what the line says now, once it
  has stood for half a second.
- Enter pressed before the line over the message field is there sends nothing:
  the words stay, the line comes, and the next Enter does what it says. Words
  put in whole (dictation, paste) could answer a question the line had not
  named yet, and those sent just as a question came went out as a message.
  With an approval that has just opened, and once the question the line named
  has closed, Enter sends nothing for half a second: a no meant for it isn't
  sent to the agent as a message.
  The same holds for such words that come back
  from another conversation or after a reload.
- The field for a password or a code an agent asks for keeps no list of what
  was typed there before, and nothing corrects or capitalises it.
- A password or a code sent as `/answer 14 …` reads "/answer 14 (withheld)"
  in the desk's chat at once, and after a slip in the command's name
  "/anser (withheld)". It stood there in clear for up to three seconds, and
  after a reload or a lost reply it was back in the message field though
  harness had it. The field on the card shows dots once it is sent, under
  Needs you and in the chat.
- What you type on the card of such a question is gone as soon as the
  question is closed, elsewhere too, and is never kept in the browser: after
  a reload the field is empty. Half a password stayed there to be read until
  "Dismiss".
- A message sent on the desk while a run waits for your answer says so:
  "Queued until you answer “Which colour?”; /stop cancels the current turn."
- A conversation with news and nothing next says "New since you looked" on
  the desk and "last message 10:07." in `/overview`. Both said "nothing
  new." beside it.
- After a restart the desk's chat says how to undo a run ("Changed 1 file in
  notes/. /undo 4186"), while it can still be undone. Its Undo button was
  gone without a word. In the log a post has the number of files its run
  changed, `changed`.
- A message you edited while it was answered is still in the desk's chat when
  harness stops before it answers it again. It was gone.
- A waiting message you changed keeps its place in the desk's chat after a
  restart. It stood behind those sent after it.
- The Log page, left open, shows the words of a waiting message that was
  dropped. They came only when you opened the page again.
- The report of a job for later is no longer shown as your message in the
  desk's chat after a restart.
- A helper's task no longer stands in the desk's chat as your message after a
  restart.
- Quiet hours like 07:00-07:00 are refused with "The two times are the
  same.", in Settings and with `/quiet`. A model's name that is too long says
  that: "A model's name is up to 100 characters."
- What a schedule posted keeps its name in front ("[check] …") in the desk's
  chat after a restart, and its lines on what was skipped or changed. The
  same goes for harness's line behind any long answer: a limit, or a reply
  that was cut. In the log such lines stand in a field of their own,
  `after`.
- A one-time schedule is shown with its weekday: "At 13:30 on 2026-12-25
  (fri), once". A wrong day shows before you allow it.
- The list of triggers says what a reminder will say, where it had "says a
  line".
- The agent's search in earlier conversations no longer finds the question
  it is answering just now.
- `/away` without the Away routine says that nothing changed.
- Asking for a person who isn't kept says "I know nobody by the name Ola
  yet", where "No one called Ola" could be read as a phone call.
- An item that harness closed itself, after a restart for one, says
  "Cancelled: harness restarted." where it said "Void".
- A question's message in Telegram keeps its links once it is answered, has
  expired or was cancelled by a restart. It showed `{app:notes}` in place of the
  link. The line that led to a save's files goes, for their page is gone too.
- A question or a reminder that names an app says "the notes app" on the
  desk's Inbox page and in `/inbox`, not `{app:notes}`; main's line about a
  question in a topic has the link.
- The name you are called by can no longer hold characters nobody sees: line
  separators, marks that turn text round, zero-width and tag characters. It
  is part of the agent's instructions. Joiners and form selectors that a
  script needs to spell a name still pass.
- A question for approval puts its buttons' names in quotation marks:
  '"Always" allows it from now on, adding this rule: …'. Once it is closed,
  its message and its item leave these lines out.
- In the desk's chat a long question is one message, and a closed one no
  longer starts with "Allow this? [15]". With Telegram connected the desk's
  chat shows how it closed as well.
- A reply that stops at the model's output limit says so after it: "The
  reply was cut at the model's output limit." It read like a whole answer. An
  app's run and a workflow's agent step say so too.
- The question about a new goal says "The first run is due now." when it is,
  and the agent is told the same. `/goal add` says it too.
- The language of the personality is a real code (ISO 639-1, or three
  letters), in any case: "EN" is kept as "en". "English" and "xx" were
  saved too, and the agent was told to write in "the language with the code
  English".
- What start says of a missing key or address is a sentence with what to do:
  "No omnigate key is stored: model calls are refused. Add it with harness
  secret add omnigate." The desk's chat adds where the provider is chosen.
- A schedule's run has one name, "Schedule: morning", on the desk's card, in
  the log's page and in `harness log runs`, where it was "Routine: morning"
  and "task morning". Goals, triggers, workflows and apps likewise. A run
  you start with `/trigger run`, `/brief` or `/goal run` is started by you
  there, in the lines about the files it changed and in its questions; the
  gate still takes it for the schedule's.
- A conversation's run is called by the first words of its message in the
  log's page, in `harness log runs` and on the desk's card, where every one
  was "chat"; a private conversation's is "Private message", and a case's
  is called by the case ("Case 2: Lost parcel"). A character that nobody
  sees or that turns text round is written as its code there. `harness log
  runs`, the desk and the floating window put a message's words in quotation
  marks, and no other title.
- A case calls the agent by the name you gave it: "Next: Bertie's: no step
  left". It said Alfie whatever the name was. `who agent` gives it a step.
- `/conversations`, `/memory`, `/session`, `/snapshots FOLDER`, `harness log
  runs` and `harness log session` give times by your clock, "2026-12-26
  09:47", as the other answers do. They gave UTC. So did the steps of
  `/workflow NAME#N`, who saved a helper in `/agents` or a workflow in
  `/workflows`, and the day until
  which something was so in `/memory ID`.
- A refused `/task add` names what you typed: "“Bins” can't be a task's
  name: a name takes 1 to 64 of a-z, 0-9, - and _ …". It spoke of a
  section's line 1. A name nobody has is "There is no task “Bins”." for
  `/task resume` too, which said that it is not paused. `/topic add news |
  feed https://…` is taken as its own help writes it. A second topic of the
  same name is refused: "There is a topic “news” already."
- The Log page says where an answer was given, "from the desk", where it had
  "via: bar", and "Item 8 cancelled", the Inbox's word for a question harness
  closed itself, where it had "Item 8 void". The Inbox
  says "from the desk" too for an answer on the chat's card, by `/answer` or
  in the message field, where it had "under Needs you".
- What was posted in a topic stands on its card, in `/card` and in the
  summaries with its time in front: "23:49 Someone has to be at home." It
  read "Someone has to be at home at 23:49".
- A question after a case's or a job's note names it: "This run read outside
  text first: the case “Boiler”." or "the report of job 3". It said "job" for
  both.
- The Log says "Goal run started: garden" and "Goal run done: garden" of a
  goal's run, which read "Schedule started" and "Schedule done", and "Goal run
  failed: garden" with the reason where it ended in an error or at a limit.
  "Goal done: garden" stays for a goal that is reached.
- A workflow you started is "started by you" in the Log, on its questions
  and in Needs you, where it read "started by the workflow “boiler”".
- `/setup routines` with every offer left ends with "No routine is on."
  It said "That's all the routines: 0 on."
- A card of a routine, of `/setup` or of `/upkeep` says its name or its
  question once: "Leaving" over "When everyone has gone out, ...", where it
  had "Leaving: when everyone has gone out, ..." under it. "Reply with it"
  and the like are gone from them: the desk has a field, and a chat's
  message ends with "(Reply with text to answer.)".
- `/bedtime`, `/evening` and the answers to `/setup` are answered at once
  while a run goes on, in one sentence: "Bedtime 23:30 is written; it applies
  after /reload, when nothing is running." The answer took 20 seconds, and
  `/bedtime` alone said only that it is off.
- `/evening 21:00` during a run stays "written; it applies after /reload"
  when a `/task add` follows in the same run; it said "at 21:00", and nothing
  would have been sent. `/evening` and `/setup` say off too once
  workflows/evening.wf was deleted, or its start line no longer names the
  schedule.
- `/Help` is `/help`: a command's word may have capitals. `/goals run NAME`,
  `/workflows run NAME`, `/tasks rm NAME` and `/triggers pause NAME` do what
  `/goal`, `/workflow`, `/task` and `/trigger` do; they showed the list.
- `/tasks` says "every 6 h", as `/triggers` does, and a case "1 event".
- `/setup home` sent twice asks once: the first question is withdrawn. The
  answer to the butler's manner says that `/persona` shows `persona.md`; it
  sent the whole file.
- A mailbox signed in to through Google or Microsoft works after `/setup
  mail` too: mail.ini was written without `auth = xoauth2`.
- Yes under a suggestion from your habits switches on the time it shows. When
  a newer suggestion had come, it switched on another one.
- Words you deny a reply with in a private conversation stay there. "The answer
  was not posted" repeated them in the conversation the reply was asked in.
- A message with no address for the model says how it is set, and that the
  provider is chosen in Settings, System, as the notice at start does.
- An item a workflow asks is "started by the workflow “boiler”", without its
  step, and the line in Main has its words without "[boiler#1]". A workflow
  with `tag no` says its name when a step fails, never its number.
- The log's lines about an item have its title and the answer ("allowed
  once"), where they had its number, and a model call's has the model's name
  beside the provider's.

### Transcripts of videos

- `download` with `transcript: true` saves what is said in a video as
  text with times, made of its subtitles, and shows it; the video itself
  isn't fetched. `language` picks another language than the video's own.
  It needs yt-dlp and a video that has subtitles (docs/tools.md).

### Household members

- A message a household member forwards is outside text now, as one the
  owner forwards is: nothing in it is kept in that member's memory.

### The desk

- An answer that allows something, and "Send" of a draft, takes no press
  until the first and the last line of the item's title, text and draft
  have been in view: on the desk, in the bar and in the floating window.
  "Show all" leads to them. What was read stays read, on the desk also when
  the window changes its size and the text is wrapped otherwise. "Deny" can
  always be pressed.
- On the desk an answer at the foot of a long list takes the first press
  wherever it looks ready, under Needs you and in the chat. One that is cut by
  more than half is dimmed until you scroll on; it looked ready, and a press
  said "The answer wasn't in view."
- On the desk a line counts as in view once it stands in the part of the
  window you see, zoomed in too. Blank lines around a text are no line of
  it.
- Lines of a text that go past because you type into its field, press Tab
  or press "Answer under Needs you" aren't read by that, nor are those the
  page jumps over, on the desk and in the bar: its answers stay off until you
  have scrolled through them. "Show all" goes to the first of them.
- Answers that move because a note comes or goes over the chat take no
  press for half a second, as all that move. So do those that move because
  the window changes its size, or because a letter or Tab moves the view of
  a page zoomed with two fingers. Before, a click could land on the answer
  beside it.
- The floating window zoomed with two fingers: a new message no longer moves
  the answers, and an answer that a new window size has moved waits half a
  second before it takes a press.
- In "Needs you" on the pages of the apps, answers that another size of the
  window moves are held for their half second also when a key, a letter or a
  new list reached the page before it was told of the new size. A press right
  after was taken then.
- An answer on its way stays pressed when you open another conversation and
  come back; until now the same button could be pressed again.
- The same goes for answers that scroll because you type or press Tab.
- Words typed for an item turn its other answers off in both of its lists,
  the chat and Needs you.
- Words typed for an item in the chat are no longer lost when you open
  another conversation: they stand in the item's field under Needs you, and
  its other answers stay off.
- With Telegram on, "Changed 1 file in notes/." has its Undo on the desk
  too, and the outcome stands in both. Undo pressed on the desk while a run
  goes says so beside the button, which can be pressed again; it stayed off.
- Undo pressed twice at once, on the desk and in Telegram, leaves the first
  press's outcome in both messages; "undone already" was written under it,
  or "Too old to undo" where the folder keeps few snapshots.
  After `/undo` the run's button is gone too.
- The desk says why Undo did nothing, under its message; the row was drawn
  anew without it. The button stays while something is left that may be
  undone later (a file changed since), also for a run that changed one
  file. It goes once a part was undone (`/undo RUN` tries the rest) or the
  run is too old, and the message says so.
- What came of an Undo or a quick reply is in view when it is there, and so
  is why nothing was undone. It lay below the chat's edge, or behind "Show
  all" of a long reply. The keyboard's focus stays with the message; it was
  at the top of the page.
- A mail sign-in's renewed token reaches mailmcp as soon as nothing runs.
  One renewed while a turn went on never did: mail stopped for up to an
  hour, and the next change made to a settings file by hand wasn't told.
  Nor did any once harness had been started again after the sign-in: its
  MCP servers were given the secrets read at harness's start. A server's
  key or app password stored anew with `harness secret add` counts after
  `/reload` now; it took a restart. While the system's store can't be read,
  a server gets the newest value harness has had. A `/stop` while the
  servers start again for a renewed token no longer leaves mail down: they
  start again once nothing runs.
- A `/reload` reads a provider's new key before it holds anything up: while
  macOS asks whether harness may read it, messages, `/stop` and the desk
  go on.
- `/Pair CODE` with a capital pairs, as a phone's keyboard writes it.
- The text a private workflow is started with stays out of the log however
  the start is typed: `/workflow run`, `/workflows start` and `/workflows
  run` left it there. So does the medicine in `/meds add`. A line break
  after a command's word is read as a blank: `/med`, `add NAME at 08:00`
  on the next line, wasn't a command, and its line in the log had the name.
- An answer sent with `/answer N` stays out of the log, and out of the
  desk's "You, on the desk: …" in Telegram, where the conversation or the
  item is private or the item asks for a password or a code, and where the
  number is missing or no item has it. The desk's chat shows "/answer 14
  (withheld)" too for a password or a code. While a question for one waits, a
  number that no open item has is withheld as well: "/answer 482135" is
  "/answer (withheld)". So is what follows a slip in a command's name:
  "/anser 482135" is "/anser (withheld)".
- `/answer 14 …` with a wide or a no-break space behind the number, as an
  input method for Chinese or Japanese types it, answers item 14. It was
  refused, and to a question for a password or a code that had just closed
  the desk's chat showed the words. It showed them too behind anything else
  that isn't a blank ("/answer 14.482135"), which still answers nothing.
- A password or a code an agent asks you for is given to that agent and not
  written down: the log, the Inbox, the conversation's file and summaries say
  "(withheld)" for it, and `state/inbox` keeps only its size. All had the
  words. So the agent asks again after a restart; and where it types the
  password into a command, that command is logged as any other. The Inbox app
  wrote "Answered: text" before any answer in words.
- An agent's question asks for a password or a code also in capitals with
  accents ("CONTRASEÑA", "WLAN-SCHLÜSSEL"), without accents ("codigo"), and
  with a hyphen that doesn't break ("Wi‑Fi"). Its answer was written down.
- The words a call is denied with in a private conversation are no longer
  kept for 30 days in the record of a workflow or a job. An "Always" given
  there no longer puts its rule in clear in the log.
- The desk's list of changes is read anew after `/change undo` too.
- The floating window you close stays closed when harness can't save that;
  the desk says "Not changed" instead of nothing.
- In the setup pages the reason beside a field goes once you change that
  field.
- On a setup page that opens with a warning Continue waits until it was
  there for a second, as for one that comes while you type.
- An answer that isn't in view takes no press: it is brought into view
  first. In the bar both hold in a page zoomed with two fingers and moved
  sideways too.
- On the desk a press counts for an answer only when it began on it, with
  the answer in view and at rest. When the answers move under a press,
  the item says "The answers moved. Press again."
- The button for new messages stands beside "Deep research" and no longer
  over the chat, where it hid the last line in a low window. It says "1 new
  message", counts what harness wrote and not your own words, and gets
  shorter where the conversation's name needs the room.
- In a narrow window the header over an app keeps the app's name, cut where
  Needs you or a live session needs the room, and stays one line high. On a
  page that says why an app isn't there a long name begins on the line of
  "Desk", as in that header.
- In a narrow window the page keeps its main heading for a screen reader
  while a live session runs or harness doesn't answer.
- An open item's text is there whole on the desk and in the bar. A long
  first line is no longer shown twice: the title ends with "…" and the text
  goes on from there.
- Open items have one order on the desk, in the bar, in the floating window
  and in the Inbox: urgent first, then the oldest.
- An item that is answered moves nothing under the pointer, in the Log and
  in Files too. A double click answers only the item it began on, and a held
  Enter presses once, in the setup pages and on "Needs you" too.
- Under Needs you in the bar a press counts from where it began, as on the
  desk: held down until an answer comes on, or begun on another item, it
  sends nothing. Nor does one that began while the answer was out of view,
  or Space pressed with the Command or Windows key. A press lost because
  the answers moved says so in the item's line.
- While Needs you is open over an app, what you type goes to the list until
  you press the app or go there with Tab. Until now an app could take the
  keyboard then and got what was meant for harness. An app that does is
  hidden until the list closes, and a line says so.
- The question about an app's save has a link "Review every file", on the
  desk, in the bar, in the floating window and in the Inbox. It showed a
  marker there that led nowhere; the link was only in Telegram. Once it is
  answered, its message in the desk's chat has no line about it either.
- An open app whose next version you allow says "This app has a new
  version." with "Reload"; until now it went on with nothing it saved or
  read reaching harness, and said nothing. It is never loaded again by
  itself. The page of apps shows an app allowed there, or its new version,
  by itself.
- In a low window (300 px, or a page zoomed in) the title, the text and the
  draft in the floating window scroll as one, in more room. The text
  scrolled inside a box that scrolled, and in the lowest its first line
  could not be read, so that an answer that allows something stayed off.
- In the floating window what was read of an item, and the place in its
  text, stays while another item has the box. An item that comes or goes
  behind the one shown takes no press away.
- In the floating window an answer that allows something stays off until
  every line of the item was in view or scrolled over by you. Making the
  window wider could bring the last line into view and turn the answer on,
  though lines between had never been. A text that one long turn of the
  wheel carries past, or its first or last line, wasn't read, as on the
  desk. What was read stays read in a window of another size.
- There a press counts from where it began too, whatever other key is
  pressed meanwhile, a held key presses once, and text counts as read only
  in the part of the window in view, zoomed with two fingers too.
- There what an answer came to is no longer shown under another item.
- Near the top of the screen that window grew past the edge when an item
  came, and its title and text could be out of sight with "Allow once" still
  in reach. It now comes down for as long as it is that high, is never higher
  than the screen, and goes back to where you put it.
- On Linux the desk app's window comes back onto the screen when the place
  it was left at is on a screen that is gone. A window that only hangs
  over an edge stays where you put it.
- The item whose text is being read there stays under the pointer while
  others come and go, and while harness stops answering and starts again.
- An app whose files were changed outside harness is no longer served in
  any part, and harness refuses its calls, until `/app approve` approves
  it. Until now this held for its pages only.
- Such an app's page says so and what serves it again, where an empty area
  stood, and the page of apps marks the app "changed".
- What Finder and Windows Explorer leave in an app's folder (`.DS_Store`,
  `Thumbs.db`, `desktop.ini`) is no part of the app. Until now an app whose
  folder was opened there could count as changed outside harness, and
  `/app approve` refused it. When harness refuses a folder for one of its
  files, it says which one.
- `/app fork` copies an app only as it was approved. Until now it copied one
  whose files were changed outside harness too, and the copy was served.
- `/app revert` brings an earlier version back only as it was approved.
  Until now one whose files were changed outside harness came back too, and
  was served. Versions kept by 0.5.1 and earlier have no record of what was
  approved: the answer says how to use one. `/app versions` marks both.
- A save of an app that fails while its files are moved (on Windows when
  another program holds one of them open) leaves the app and its data as
  they were. Until now the app's data could be lost then. `/app revert` and
  `/app fork` do the same, and the answer says how the app stands.
- A save of an app installs what the question showed. When its copy changed
  after the question was asked, nothing is installed, and the answer says so.
- A save of an app is compared again with the version you use when you
  answer. When you approved another one meanwhile, brought an earlier one
  back or removed the app, nothing is installed, and the answer says so.
  Until now such a save replaced your version, and a later save could delete
  its files. A kept version is never overwritten by another one now.
- The question to save an app whose files were changed outside harness says
  that they were, and lists all the app would read and do.
- A browser too old to open apps (Safari before 16.4) says so in the app's
  place.
- The Inbox shows an answered item where it went when no other was in view,
  and leaves no empty room over a row nobody was looking at. "Show less"
  there and in the Log stays under the pointer.
- An answer in words, sent in the desk's chat or with `/answer`, is kept and
  shown in the Inbox as given there. Until now it said "in Telegram", also
  where no Telegram is connected.
- The bar says "Urgent" while an urgent alert is open, and the Inbox says
  what the desk says about it. Words typed under Needs you in the bar come
  through a reload, as on the desk.
- A fork of a built-in app is shown in the same fonts, and where two apps have
  one title the page of apps and the desk's list show their names beside it.
- The desk's list of apps has an app changed outside harness too, marked
  "changed"; its page says why it isn't shown.
- `/apps` and `/app approve` say what is wrong in an app.ini they can't take,
  and the page of an app changed outside harness has the command with its name.
- The page that says why an app isn't shown has the theme of `[desk] theme`,
  as the pages around it.
- Files lists names without regard to case or accents and numbers by their
  value, as Finder and Windows Explorer do: file-2.txt stands before
  file-10.txt, Émile before Emma.
- The review page of an app's save shows app.ini's size and SHA-256, as it
  does for every other file.
- Open apps follow a change of `[desk] theme`. In the Log and in Files the
  second press of a double click opens nothing, and a list that has just
  been drawn takes no press for half a second.
- "Off" chosen right after a provider under Read replies aloud turns it
  off again, and until it has, the page names where replies are sent.
- "Off" also ends the reply being read and drops the ones waiting, chosen
  in another window too. "Not sent" keeps its line when a reply can't be
  read aloud.
- A model or a voice typed for a provider that harness then refused is no
  longer sent to the old one: it stays in its field with "Not saved: the
  provider wasn't changed." Two quick changes of one field are saved in the
  order they were made.
- Under Changes, "Undone" and its time can be read in a narrow window too,
  and no date or time is broken over two lines.
- In the Log and the Inbox no full stop stands before " · ".
- A folder that opens late in Files leaves the keyboard where it is, under
  Needs you in the bar for example.
- Files says how many links a folder holds. It doesn't show or follow them,
  and a folder with links alone was called empty.
- Files asks again by itself when what comes back isn't harness's answer, as
  the Inbox and the Log do.
- Text copied from Files keeps its empty lines, and the clear parts of a
  picture show a checkerboard, so dark ink can be seen on the dark theme.
- Page Down and the arrows scroll the review of a save and the page of apps
  from the start.
- The Inbox and the Log date their times past midnight while harness isn't
  answering too.
- In Settings a personality, a portrait or the theme walked to with the
  arrow keys is saved once, when you stop: the ones you pass are not.
- A line cut in Settings has "Show all", and an open "i" fits the window,
  also after the window has changed its size.
- The title of what waits has even lines, on the desk, in the floating
  window, in the bar over the apps and in the Inbox: no word stands alone
  on the last one, and a path goes on to the next line after a slash.
- A press made while the theme or the portrait's size changes is no longer
  lost.
- A personality's portrait comes with it also when the page is loaded anew
  before the personality is saved, or when one chosen after it is refused.
- An item that closes while you are on it says how it closed, as harness
  recorded it ("Withdrawn: its run stopped."), on the desk, in the bar and
  in the floating window, and so does the answer to a press on a closed one.
- An open task of a case is called "your task" under its conversation, in
  `/overview` and in the summaries: "waiting on you" says only what needs
  an answer, the same items the desk lists under Needs you.
- A conversation opened with the mouse has the caret in its message field.
  From the keyboard the focus stays in the list.
- "Not sent: harness isn't answering." is "Not sent." once harness answers
  again, in the drafts of other conversations too.
- In a narrow window the end of a long conversation keeps its room above
  the message field.
- Mute no longer shows for a moment on a desk that says nothing aloud.
- The answers to a question ("Allow once", "Allow 24 h", "Deny") are all
  drawn alike and stand further apart. Until now the one that allows was
  the only filled one.
- The Enter that finishes a word of an input method (Japanese, Chinese,
  Korean) no longer sends the message or the answer in a WebKit from before
  April 2026.
- A command that waits for your answer is never broken inside the dashes of
  an option, or it read as another command: `--save-dev` goes on to the next
  line whole, on the desk, in the floating window, in the bar over the apps
  and in the Inbox. What is copied is the command as it is.
- The Log says "No line matches." and "No lines yet." only of lines it has
  read. Until then it says "Loading…" or why they didn't load, whatever is
  typed in the filter.
- The Log's filter and lines are drawn once the runs are there, so they no
  longer move down as the page loads.
- The page of apps and the desk's Apps list the apps by title, with numbers by
  their value: "App 2" stands before "App 10". Until now they went by the
  app's name, which isn't shown.
- In the Log and the Inbox no date, count or "Run 9" is broken over two
  lines, and times stand under one another in figures of one width.
- A day of another year, more than 180 days away, has its year: on a
  message, under Lately and Changes, in the Log and in the Inbox.
- In the Inbox the words of an urgent item, and of one opened by a link,
  stand in line with the others. Its mark is in the page's edge.
- Signed out, "Open the desk." in the floating window opens the desk.
- Connectors and Changes that harness can't read say "didn't load", with
  the reason and "Try again", not "No connectors yet." or "No changes yet."
- Connectors and Changes, left open, are up to date when you come back to
  the window: a connector signed in from a terminal, a change undone in the
  chat. They stood as they were when the tab was opened. Nothing in view
  moves for it, an open explanation stays open, and the filter you type in
  stays where it is.
- A connector that takes no registration says that `harness connect NAME`
  names what it needs, a client of your own, not that it turns it on.
- Settings list the connectors by title, the connected first. Google
  Cloud's have their own names ("Cloud SQL", not "Google Cloud Cloud SQL"),
  and the filter looks for each word by itself.
- A name or an address in `persona.md` and in Settings is up to 40 letters
  of any alphabet. Letters such as "é" or "Ж" counted as two.
- Under Changes, an Undo that asks "Press again to undo." and is moved, by a
  new size of the window say, takes no press for half a second there.
- Under Changes, a refused Undo has a column wide enough to read in a
  narrow window, with "Show all" under it.
- A line of facts in Settings that needs a second line breaks before a "·",
  and not inside a count.
- A refused field in Settings has its outline in the red of the refusal
  while the focus is in it.
- In a narrow window Settings keep 16 px on either side.
- With wider text spacing set in the browser, the lines under a field in
  Settings are no longer cut through.
- In a narrow window the message field stays where it is while a
  conversation loads, and a wheel or a trackpad that comes to the end of the
  conversation no longer moves the page under it.
- Zoomed in with two fingers, the desk can be moved about with the pointer or
  a finger on Settings or a bubble too. Those took the movement and the view
  stood still.
- In a narrow window a live session has two rows in the top bar, the app and
  until when over "paused" and "dry run", so neither of those is cut.
  Everywhere they stand in that order.
- The keyboard's ring is drawn whole round the conversation, off its text.
  On an answer that is off or held for a moment it isn't dimmed, on the
  desk, in the floating window and in the apps. In the side panel what the
  keyboard goes to is no longer under the panel's faded foot.
- With letters set wider in your browser the small portrait's line has a
  second row where it would be cut.
- "Desk" and "Live session" at the top of an app lead back to the
  conversation you came from in that tab, not always to Main.
- A name at the top of an app that needs two rows has the second under its
  first letter, and "Desk" stands beside the first. In Files the folders at
  the top begin in line with the page where they take several rows.
- With letters set wider in your browser the name at the top of Log, Inbox
  and Files stays whole beside a live session, which is "Live" there.
- When harness doesn't answer, or refuses to stop a live session, the line in
  the desk's top bar is whole in a narrow window and with letters set wider:
  where it would be cut it says less, and its tip has all of it. It is
  written once, so a screen reader isn't given it again at every try.
- With high contrast colours set in the system, "Live session" is underlined
  as other links are, an urgent item under Needs you keeps its mark, and an
  item in the Inbox opened by a link has a mark of another shape.
- A time from the other side of a clock change is shown as your clock had
  it. In December a message of 10 July at 10:00 said "10 Jul 09:00", and one
  sent at 00:30 had the day before. So it is on the desk, in the floating
  window, in Settings' Changes, and in the Inbox and Log apps. An app gets
  the clock's changes with its answers (`utc_changes`, docs/apps.md).
- Arabic, Hebrew and other text from right to left stands in the order it
  was written, on the desk, in the floating window, in the bar, in the
  built-in apps and in Settings: each line runs from the side its own first
  letter asks for, with the times and numbers between its words, in an answer's
  button too, in an open item, in the chat, and in the fields while you
  type. Commands, addresses and amounts with their currency keep reading
  from left to right inside it.
- A name or title in such letters no longer changes the place of what stands
  beside it: "Send to X 500 PLN" and "X, 21:52" read in that order whatever
  letters X has. One that is too long for its place is cut at its own end.
- The name of the app a live session is on is whole in the top bar at every
  width: "Live session:", the desktop and the mark make room for it, and a
  long name has a row of its own. When the session is paused nothing in the
  bar moves.
- A "Stop session" that was refused no longer hides the app, until when,
  "paused" and "dry run". It is said beside or under them, and goes when the
  session is paused or goes on, when it ends or another begins.
- In a message too, in its words and its code, an option ("--save-dev") is
  never parted at its dashes. What stands before and after an option runs on
  in the same line.
- A field that gets the focus or is typed into comes into view whole, with its
  ring, in a low window too, and stays so as the message gets longer.
- The keyboard's ring is at full strength on every button that is off or held
  for a moment (Stop, "Stop session", Undo, "Save words", "Discard"), and
  on an answer's field while it is sent. Only the words are dim.
- The ring round the "i" over the conversation is whole while its bubble is
  open.
- A long name in one word over a message breaks in its place. It made the
  conversation scroll sideways in a narrow window.
- Zoomed in, a finger or a wheel over an open bubble in Settings moves the
  view. It scrolled the pane under the bubble, and that shut the bubble.
- In a very small window a bubble opened with the pointer lies inside
  Settings, and its last line can be scrolled to. Opened a second time it
  lies in the same place. It was longer then, and Settings jumped up under
  the pointer.
- In a low window the Tab key brings "Close" in Settings into view. It had
  the focus over the upper edge, where nobody saw it.
- When an answer of harness breaks off, the desk says "harness isn't
  answering." and no longer the browser's own error. After a change in
  Settings it doesn't say that the change was or wasn't saved, and shows what
  harness has once it answers again.
- An answer the desk can't read, such as an error page of a proxy, is said in
  one plain sentence, with "Try again" where a list would stand. It showed
  the page's source, or "undefined".
- The Inbox, the Log, Files, the bar over an app and the small window do the
  same. After an answer that broke off, the Inbox said "No open items.", the
  Log "No runs yet." and its check that a line had been changed, and an
  answer from something between could read as "Answered".
- An answer that reached harness, and whose reply broke off, is no longer said
  not to have reached it.
- The small window reads harness's state again 4 seconds after a read that
  failed; it could take 25.
- Connectors with a number in their title are in the order of the numbers.
- In a very small window the first lines of "Your own words" in Settings, and
  what is typed there, stay below the tabs, and the lower edge of an "i"
  bubble is in view.
- The same "i" pressed again on a setup page keeps its place in view when its
  text closes.
- A Hebrew or Arabic name in straight quotes, with a number in it, reads in
  its own order in an English sentence, as it does in curly ones.
- When harness stops answering while "This app has a new version." stands
  under an app, the line that says so fills the same strip. A dark band was
  left between the two.
- The half second in which a new answer, or one that has moved, takes no
  press counts from the first frame that shows it, on the desk, in the bar,
  in the floating window and in the desk app's own questions. It counted
  from the moment the page had made it: in a window that was hidden, or slow
  to draw, a click already on its way could land on an answer nobody had
  seen yet. The answers look ready the moment they can be pressed again,
  also on a busy computer.
- When the window changes its size, or a phone is turned, the field, button
  or item you are at stays in view, or else the item or line you were
  reading; making the window as it was brings back what it showed. The page
  kept its number of pixels and showed another place.
- What you were reading under Needs you also keeps its place when you had
  pressed Send, Settings or another button before. The page went to that
  button or to its top.
- When an open item is answered or withdrawn, the one you are reading under
  it keeps its place in the window. It moved up by the height of the other
  one, often out of view, and a click meant for the one that went could open
  what had come there, a conversation or an app.
- Under Needs you the next open item comes into view when you answer one with
  the mouse and leave it there. After the last of the list the others stood
  out of view above it. With the mouse gone on, or the list scrolled on, by
  wheel, finger or key, nothing moves. A box that says "Answered elsewhere."
  is passed over while an item is open.
- A page or a side panel you hadn't scrolled is at its top again once the
  window is as high as before: after a phone's keyboard, or a low window. It
  stayed where the low window had put it, with the live session, the avatar
  or "Needs you" out of view.
- When the window is made narrow while you are at an answer or at the field
  of a question in the chat, the keyboard goes with the words to the same
  one under Needs you, and back with all you typed there when it is wide
  again. It was at the top of the page then, and the next letters went
  nowhere.
- "Sending this denies the open question." stays in sight over the message
  field in a low window too. Another note there could push it out of view.
- A title or name written from right to left keeps its first words where the
  line is cut: on the small avatar's card, and in the line of a live session.
  It kept its last ones.
- A long name of the agent ends with "…" in the message field when it
  doesn't fit; it was cut in the middle of a letter.
- The button for the avatar's size stays where it was pressed when the page
  is scrolled.
- An avatar that loads during a live session has the pose of a harness at
  work at once. It stood at rest until something else changed.
- What is said under an item ("Not answered: ...") no longer covers the edge
  of its field or its answers at the foot of the side panel.
- Words typed but not sent are there again after a visit to the Inbox app.
- A window that was signed out says so of a message it couldn't send, and no
  longer that harness isn't answering.
- A question that waits stands in the conversation from the start, and what
  harness says after the answer comes below it.
- Lately is hidden while it is empty, and the note under "Deny" says what a
  deny does.
- Every line of Lately has its own words. With two or more, the older ones
  showed the beginning of another line, with broken letters behind it.
- Lately keeps its lines over a restart, on the desk and on the topics'
  cards in Telegram, which said "Lately: none." then. A private
  conversation's lines are not kept.
- In the Log every line says what it is about: an item by its number, title
  and answer, a model call by its model, a command as you typed it, a message
  with the "[check]" in front of it. Many said only their kind.
- A schedule has one name in the Log, "Schedule: check", in the list of runs,
  over the open run and in its lines; so have goals and triggers. The filter
  finds a line by these words and by the log's own.
- "130 new runs" in the Log goes once the newest runs are shown. With more
  than 100 of them it stayed, whatever you pressed.
- A run that ended, or was cut off when harness stopped, no longer says
  "Running" in a Log that was left open.
- In the Log a run's title stands in quotation marks where it is the words of
  your own message, as it does on the desk.
- Harness's own lines behind a message (what a schedule skipped, a limit, a
  reply that was cut) are in the Log's line of it as "added by harness: …", also
  when the message is long, and the filter finds them. A long text opened with
  "Show all" keeps its paragraphs.
- Back or Forward to a run while harness isn't answering opens it by itself
  once harness is back, unless you have typed in the filter or pressed
  something else since.
- Files and the Log stand where you left them when you come back from another
  page: the Log at the line or run you were reading, whatever was written
  meanwhile, with the filter's words and all runs if they were shown. In
  Files, Back to a folder whose file is gone puts the focus on the row in its
  place; it was on "Workspace", out of view.
- An app that is open while harness starts again: a press in the Log or Files
  says "Not opened: signed out." as the line at the top does, and once you are
  signed in again elsewhere the page goes on by itself, with what was typed
  and where you were. Before, it said "Signed out" until it was loaded again.
- A reload of the page (Cmd+R) keeps the open run or file, the Log's filter
  and the place. It led back to the list.
- "Not opened: harness isn't answering." in the Log stands above the page's own
  line at the foot of a narrow window. That line covered it.
- The Log says first what happened, also where it didn't: "Alert 2 not placed",
  "Workflow message not delivered", "Still not sent". It said "Alert 2 rang",
  "Workflow told" and "Held before, sent" with "no" further on in the line. A
  message whose file didn't arrive is "Sent without its file", not "Failed",
  and one that arrived with some of them "Sent with 1 of 3 files".
- A desk or an app that stayed open while harness was updated says "harness was
  updated." with "Reload" beside it, which keeps what is typed in the desk's
  message field. It went on with the old page and said nothing. The floating
  window loads its new page by itself when nothing in it is open.
- A long message whose first part arrived and whose rest did not is "Sent in
  part" in the Log, and the desk says under it "Only the first part is
  delivered to Telegram yet.". Both said it wasn't delivered. Only the rest is
  sent again; the part that had arrived came a second time.
- "Send again" of a message for WhatsApp or iMessage sends it there with
  Telegram off too. It said it was delivered, and sent nothing.
- A message kept to be sent again is "Not sent yet" in the Log, with the number
  of its item, which failed ones have too. It said "Kept", without the item.
- "Verify the log" names the line it found by its time too, "line 51 (08:23:36)",
  and `line 51` in the Log's filter shows it, however old it is. Where part of
  the file is damaged so that no line ends in it, it names the line before:
  "the log can't be read after line 51". It said "Not checked", and
  `harness log verify` ended with an error.
- Back from a run opened in a low window: the focus is on the row that was
  pressed. It was on the title of the run shown again, often out of view.
- "Show all" over the runs, pressed by a key, puts the focus on the first run
  that came. It stayed on "Show less" behind them all.
- Words selected in a file stay selected when it changes both before and after
  them.
- Files reads the open folder or file again when you come back to it, and
  every 20 seconds while you see it. What you read stays in its place, and a
  screen reader is told only of what you opened yourself.
- In the Log and in Files a list drawn in a hidden window takes no press at
  the moment the window is back: its half second counts from the first frame
  you see.
- An app opened on the desk says "Signed out. Open the desk from the Gweyn
  Harness app." when its session is over. It said that its link was from an
  earlier start, though no link had opened it.
- The page "Apps" fits its header again when you change the browser's text
  spacing, and an open list over an app never gives the page scroll bars.
- In the Log no dividing line stands under "No line matches."
- "Verify the log" says when lines are missing from the end of the log, or all
  of it, and how many are left. It said that all lines were as harness wrote
  them.
- In the Log a workflow that waits is a line of kind "Workflow" ("Workflow
  waits: trips#3 · waits on: item"), and a refused call of a job's worker one
  of kind "Gate"; the filter finds them by those words, in older logs too.
- The Log's line of an undo names its run ("Files · Run 15"), and `run 15` in
  the filter finds it. It says what was put back and what wasn't: "Undone: 3
  files in notes; 1 changed since, left as it is", "Undo: nothing put back in
  notes". The page of that run and `harness log session 15` say the same; an
  undo from before that run began isn't told of it (a log begun anew gives its
  numbers again). Files that stay because harness keeps no copy of them are
  named as such, after a restore too: "2 left as they are: no copy of them is
  kept".
- A log whose last lines are gone when harness starts gets a line that says so,
  and harness says in main which line that is. The message waits until it gets
  through, also where the first start is a single command such as
  `harness memory list`. Before, it sent you to `harness log verify`, which
  found nothing by then.
- Changes of Settings that weren't saved: the line under the chat names one
  that is still open and how many more there are, until none is left. It
  went on naming one that was saved since, or none at all.
- A refusal counts as seen only when it was in view for a second with
  nothing over it, and what harness was away for keeps its "Not saved." until
  then.
- What is said of a refused choice goes once harness has that value after
  all, set elsewhere; with another value than before, once it was seen.
- A theme or a size refused in the top bar is said until harness is back,
  whatever Settings has open; it no longer takes the place of an older one
  there.
- Escape in Settings keeps a value harness refused, as Close does, and
  Enter sends it again. So it does when a letter was typed in it and taken
  away again.
- A change that couldn't be undone keeps its own words; the reason stands in
  the line of its number and time.
- No field of Settings cuts what is typed or pasted. Over 40 letters the
  limit stands under "Name" and "Addresses you as", and harness's answer
  comes with the refusal. A very long text pasted into "Your own words" no
  longer holds the page up for seconds.
- A photo refused after "Your own portrait" was folded opens it.
- When the control with the keyboard's focus goes, the focus stays in its
  tab: Model and Voice, as replies are switched off elsewhere; "Show all" of
  a change that couldn't be undone; a portrait that is gone.
- System shows the workspace folder, and says when the provider in use has no
  address set.
- Back to the Log, Files or the Inbox after harness was started again opens
  them, every time, at the run or folder that was open; often the page
  stayed empty. No page of the browser's own shows on the way, nor a white
  one in the dark theme. When an app doesn't load, the page says so ("The Log
  didn't load.") and has "Try again".
- After a load of the page, or by way of the desk, Back in Files leads to the
  folder a file was opened from, also where that was never scrolled; nothing
  happened before. In the Log, Back then has what was typed in the filter,
  and a run's own filter is no longer mixed up with it. In both, the focus is
  on the row that was pressed, as without a load.
- A load of the Log with a run open leaves the focus alone in a narrow window
  too.
- The Log's filter says "No match in the newest 500 lines." where older lines
  weren't looked through; "No line matches." was there for both.
- An app's page left open while harness was started again keeps harness's fonts
  also for what comes later, such as a question's title; it was shown in the
  system's.
- In a narrow window no slit is left between the two lines at the foot of the
  Log while harness isn't answering.
- A run harness was killed in reads "Cut off: harness stopped." in the Log's
  list and on its own page after the next start, also in a page left open
  meanwhile; it had no end there. Its line names the `/restore` that puts the
  files back, and which folders differ from the snapshot of before the run.
- The Log says "Sent later" of a message whose channel asked to wait, and
  "Sent in part, the rest later" where its first messages had arrived; it
  said "Sent" of both. "Channel asked to wait: 20 s" says how long.
- In the Log an undo says how many files are links now, a `/restore` which
  runs of a killed harness had a command going in the folder, and the line of
  such a command that `/stop` ended names its run and stands on that run's
  page, as in `harness log session`.
- The Log says what did not get through in plain words ("Not delivered: the
  topic's card"), where it had "what: card" and "what: raw", and why a goal's
  run failed before whether its message was sent.
- In the bar over an app and in the Inbox an answer at the foot of a long list
  takes the first press wherever it looks ready. Just over the foot a press
  said "The answer wasn't in view." while the whole answer was to be seen. One
  that is cut by more than that is dimmed until you scroll on.

### Times

With `utc_offset = auto`; a fixed `+HH:MM` works as before.

- What harness writes about a moment (when an item was answered, who joined
  when, `/away`, `/promises`, `/changes`, `/history`, trips) goes by the
  clock of that day, not by today's.
- So does a time named past a clock change: `/away until 10 jul 18:00`
  typed in December, a promise's due time, a workflow's `wait until`.
- A daily schedule runs once on the days the clocks change. In spring one
  late in the evening (23:50) was left out that day; in autumn one before
  01:00, or one with `on =` in the hour that comes twice, ran twice. One at
  a time the spring night leaves out comes an hour later: 02:30 at 03:30,
  no longer at 03:00. (A brief at such a time still comes at 03:00.)
- `late` counts the minutes that went by, on the night of a clock change
  too: 23:00 with `late = 3h` may still start at 03:00 in spring.
- The computer is woken for a weekly schedule in the hour that comes twice.
- `/history` takes and gives a time in the hour that comes twice with a "Z",
  in UTC (`before = 2026-10-25T01:30:11Z`): by your clock it would be two.

### iMessage

- A message read in the moment Messages was still writing it could be passed
  over and logged as "a group chat". harness now waits up to 10 seconds for
  Messages to put it in its chat.

## 0.5.1 (December 2026)

### Deep research (phase 1)

- `/deep QUESTION` and `harness research "QUESTION"` start a research run:
  many wordings of the question, several Brave result pages (and MCP
  search tools named in `[research] engines`), pages read in full with
  `fetch`, and a report in `documents/research/` that cites every finding
  and lists what was read and what was found but not read. `/deep on`
  offers the agent a `research` tool, asked every time and refused in
  runs nobody watches; `allow research` does not lift the question.
  `harness research` runs in the terminal with progress on stderr and
  prints the report's path; Ctrl-C stops it and the report of what was
  kept is written. `[research]` holds the limits. Not yet run against
  a real search engine or model (docs/research.md).

### Approval questions in plain words

- A question's first line says what the call does, the tool's own name
  after it: "Run a command (shell): git log -3", "Open a web page (fetch):
  …", "Spend or move money (…)". The exact command, address or arguments
  stay as they were.
- "It only reads the page (GET): nothing is sent but the address." for
  "Method: GET, no body."; "Allow 24 h also allows, for 24 hours: …" for
  "Allow 24 h grants: …"; "Always allows it from now on, adding this rule:
  …" for "Always adds to rules: …".

### The desk

- The desk app's window on Windows and Linux fits a small screen: it
  opens no larger than the screen's work area and can be made as small.
  Before, its foot could hang off a laptop's screen at 150 %.
- On Linux `[desk] theme = system` follows a bright desktop; its pages
  were always dark. On Windows and Linux the window has the page's
  colour from the first frame.
- An open, resting desk window takes about 3 % of one core and 0.5 % of
  the GPU, from 13 to 20 % and 7 %: the outline's and the portrait's
  breath step about four times a second, and the working state's scan
  line moves by transform (docs/benchmarks.md).
- Stop beside Send while anything runs (what `/stop` does).
- Switching the theme or the avatar's size no longer makes harness say
  "The settings files changed … send /reload"; a hand edit made before
  still does.
- A screen reader hears each new reply once, whole.
- An item's message on the desk leaves out "(Reply with text …)", meant
  for chats; the desk's item has its own field.
- "Telegram is off. The desk is the only way in." is said the first time,
  not at every start.
- Larger text in the chat (16 px) and the side panel; "Nothing needs
  you" for an empty Needs you; the message field says whom you write to.
- The floating window (the Windows desk app, `[desk] float`): a small
  window on top of the others with the avatar's portrait, what harness is
  doing and the first open item with its answers; the portrait opens the
  desk. Off, it costs nothing: its web view is let go.
- A Deep research switch at the chat's head: `/deep on` or `/deep off` for
  the conversation open there. `/deep on` in main works before an owner is
  paired too (it said "Not switched" on the desk alone); main takes it at
  pairing.
- A row of answers that has just come or moved takes no press for half a
  second, on the desk, in the apps' list and in the floating window: a
  press already on its way can't answer something else. After an answer
  the focus goes to the next item, not to a button.
- No item can be answered while harness isn't answering. An item answered
  elsewhere stays, its answers off: with what you were writing in it until
  you dismiss it, or under the pointer until the pointer has left it.
- An answer from the desk, the bar or the floating window names the item it
  was given to, not its number alone: it can't land on another item that
  has the number by now.
- A character that hides or reorders text is marked and written as its
  code in every item that waits for you, and in an app's draft
  (docs/gate.md).
- Each conversation keeps what you typed in it and didn't send, also while
  an app is open or the page is loaded again; a refused message goes back
  to its own conversation.
- Replies show their Markdown as Telegram does: bold, italic, code, lists
  and links. An item is never formatted.
- A recording harness didn't take can be sent again ("Try again").
- A live session is in the top bar, with "Stop session".
- Settings says at each setting what wasn't saved and why; Undo under
  Changes asks once more, and its row says what came of it. The avatar
  can be "None".
- Settings change while harness works: the portrait and the voice at once,
  the provider and the models by themselves when the run ends (before:
  refused, or "send /reload").
- The bar above the apps says that a live session is running and leads to
  the desk, where it is stopped.
- The Inbox keeps the row you are at when new items come. The Log says
  which runs are still going.
- The desk app's own pages follow `[desk] theme`; on the Mac its window
  fits a small screen. A warning there must be in view before Continue
  goes on.

### Clouds

- Connectors for every service of AWS, Azure and Google Cloud, on the
  providers' own servers (docs/mcp-and-connectors.md, Clouds): AWS through
  the AWS CLI (AWS Labs' AWS API MCP server, read-only and change entries)
  and AWS's hosted server for scripts; Azure's MCP Server with every
  namespace; Google's Cloud CLI server and 57 product servers.
- A shell command that runs `az`, `aws`, `gcloud`, `bq` or `gsutil` and
  does more than read is asked every time and never run unattended.
- mcp.ini's `always_ask =`: tools asked every time, as money tools are;
  `destructive` names every tool its server doesn't mark read-only or
  harmless, `writes` every tool it doesn't mark read-only.
- mcp.ini's `commands = TOOL:FIELD`: a tool that runs a command line (or
  a list of them) is asked every time unless the command only reads.
- Which cloud command only reads is told by its CLI's own rules (an
  audit of 2026-12-20): the verb decides, never a resource's name after
  it (`gcloud compute instances suspend list`); `aws configure get` and
  options that print or send credentials (`--debug`, `--log-http`,
  `--endpoint-url`) are no read; queries, filters and formats in quotes,
  global options before the command, and reads of key ids, secrets'
  names and password rules are. A shell command that hides the program's
  name in quotes, a backslash, a backtick or a caret (`a''ws`), or runs
  it in backticks (`` echo x`aws …` ``), counts as running it. On Windows
  a `'` in a shell command is no quote (cmd keeps it as a character), so
  the words inside count one by one. AWS's first word is a service,
  never a verb.
- The `cloud-ops` skill in `examples/cloud/skills`: inventory, waste,
  one change at a time with a way back.

### Memory

- Every memory item says where it came from, written by harness when it
  is saved: who wrote it, the run and conversation, the matter in front,
  the sources of any text you did not type that the run had read, and
  whether you were asked. `/memory ID` shows one item whole with these.
  Items from before have no source and are shown so.
- An item saved after the run read text you did not type is marked for
  the model, in the prompt and in `recall`.
- After a save the model is shown the items nearest to the new one, and
  replacing one of them with the new text leaves a single item. With
  `[memory] history = on` (off unless set) a fact that changed keeps what
  it said before, with the day.
- Items are shown with the day they were written. One line says how to
  use them, and harness tells the model what memory is for.
  `[memory] read_first = on` tells a smaller model to read its memory
  first.
- Past `[memory] max_bytes`, the items a message is about come with the
  message (a quarter of the cap), and the part before it (the items
  touched last, three quarters) no longer changes with each message.
  While all items fit, nothing changes.
- `scripts/memory-check.sh`: a test set for memory with a real model
  (kept facts, the log, a changed fact, leakage, planted text, two
  matters in one conversation). Its checks are proven against the
  stand-in; no real model has run it.
- Experimental, off unless set: `[memory] by_matter = prefer` keeps the
  items saved on other matters out of the prompt while a matter is in
  front (`recall` finds them); `apart` hides them from `recall` too.
  `/memory ID matter TITLE` (or `none`) files an item.
- Experimental: `/memory review` has the agent go over its memory
  against the log and propose changes. Nothing is written until you
  accept (`/memory proposals`, `/memory accept N`, `/memory drop N`),
  and each proposal names the run in the log it rests on.
  `[memory] review_days` sets a regular one (off unless set).
- Memory and `history` find a word with or without its accents
  ("kraków", "krakow"). Both word indexes are made again once.

### Live sessions on the Mac's screen (experimental)

- `/live DESK APP [MINUTES] [dry]`, typed in the desk's window or in
  `harness chat`: for some minutes (10, at most 60), what you ask in that
  conversation is done in that one app without a question for each
  click. deskmcp keeps every action in the app. An action that says it
  cannot be undone is still asked, and so is every other tool.
- Esc twice stops everything; your own key or click pauses typing and
  clicks until your next message. `/live stop` ends a session, and the
  desk's window shows a strip with Stop while one runs.
- A dry session checks every action and does none.
- A session started in the desk's window ends when that window closes.
- `harness receipt N` of an action in a session shows where its time
  went (`times.live`): the look, the model's answer, the desktop.
- A few plain commands are done at once with no model call: `scroll
  down`, `next tab`, `zoom in`, `press cmd+s`, `type TEXT`, `again`.
- In the Mac desk app, control+option+space held while a session runs
  records what you say, from any app (needs `[voice]`). `[desk]
  hold_to_talk` names another key.
- Needs deskmcp and headsight from this repository's main branch, and
  Input Monitoring for the app that runs harness, besides Accessibility
  and Screen Recording.
- Not yet run on a real Mac screen: tested against stand-ins.
  [Desktop use](docs/desktop.md#live-sessions-experimental-macos).

### Text in pictures

- Where tesseract, or on macOS a headsight that reads files, is on the
  computer, harness reads a picture's text with it before the model sees
  the picture. On Windows with no tesseract it uses Windows's own text
  recognition, through Windows PowerShell (run on GitHub's Windows build
  machine and on one Windows 11 machine). Nothing is sent for it. Off: `[documents] ocr = off`.
  `harness doctor` says which program is used ("Text in pictures").
- An image whose text holds a stored secret is not sent: its text goes,
  the secret masked. The text is searched as written and with the letters
  recognition confuses folded together.
- An image's text stands in for it where the image is not sent (a model
  that takes no images, a later turn, hidden values).
- A picture an MCP server returns (a screenshot) is read first too while
  a secret is stored, and one that shows a stored secret is not passed
  on: its text goes, masked.
- A scanned PDF gives text: its pages' pictures are read, up to 20 pages.
  JPEG pages need nothing more; other pages need `[documents] pdftoppm`.
- `harness ocr FILE` prints an image's or a PDF's text with no model.
- A language the program can't read with is named: `harness ocr` and
  `harness doctor` say which language Windows has no text recognition
  for, or tesseract no data for, with the ones tesseract has.

### Phone calls

- **Try calls, for showing harness to someone else** (`[phone] try_calls
  = on`, off as it comes). A page at the calls' address with `/try` added
  asks for a phone number and a code; with the code, harness rings that
  number once, says an AI is calling for a demonstration, reads a
  practice alert and takes "I'm on it" as a real alert's call does. After
  that the person talks to the agent as a guest: a guarded action still
  becomes your question in the chat. Limits: the code (ten wrong ones
  stop it for an hour), the countries in `try_prefixes`, `try_per_day`
  calls a day and two to one number. For a made-up home only, never your
  own data folder; [docs/phone.md](docs/phone.md) shows one built on
  homemcp's stand-in flat. Experimental: stand-ins only, no real call.
- The end-to-end script has a try call: asked for on the page, placed
  through Twilio's stand-in, answered by `harness-fake --phone`, and the
  guest's question answered by the agent. The log says where calls are
  served (`"event":"phone listening"`).
- **Your phone can ring for an urgent alert nobody answered.** A step of
  `escalate` may be `call`: `escalate = 3m call, 10m anna` rings your own
  number through Twilio after 3 minutes, says an AI is calling, reads the
  alert out and takes a plain yes or no (or a key) as your answer, logged
  as yours. Off until `[phone]` is set, and it calls no number but the one
  you name there. Experimental: tested against stand-ins only, no real
  call yet. [docs/phone.md](docs/phone.md).
- **Calls to your Twilio number can be answered** (`[phone] dial_in =
  on`). Anyone can leave a message: it reaches your chat as the phone
  heard it, and no model reads it. A caller who keys your PIN talks to
  the agent as a voice in the house does; anything guarded still becomes
  a question in your chat, and a yes said on the call approves nothing.
  Wrong PINs end the call, and five in a row stop the PIN for an hour.
  Experimental: stand-ins only.

### Purchases (fixes from the audit of 2026-12-19)

- A trigger's poll of a server that controls the desktop waits while
  keygate's checkout window is open, as the agent's own calls do.
- While `spend_checkout` runs and right after it returns, harness asks
  again whether a checkout window is open: an answer from up to 2
  seconds before no longer lets a desktop call through. Once it has
  answered `opened`, desktop control waits until keygate shows the
  window (up to 30 seconds): spendmcp says `opened` as soon as it has
  started keygate, a moment before keygate holds its window.
- spendmcp started through a launcher (`npx -y spendmcp`, `node
  /opt/spendmcp/main.js`, `sh -c "spendmcp serve"`) is known as
  spendmcp, and its `--state` and `--rules` are read wherever they
  stand in its command, as spendmcp reads them. It is known by its
  program only: another server with spendmcp in an argument (a log's
  path) is not.
- `web` `hand_over` refuses a request whose domain is a public suffix
  (`co.uk`) or one label, and a hand-over file spendmcp never took is
  deleted a day later (when the next is written, or harness starts).
  The suffixes are keygate's list of 56, not the whole public suffix
  list ([limits](docs/limits.md)).
- On Windows only spendmcp's server may let a program leave its job
  (keygate's window); what any other server starts ends with it.
- Purchases, after an audit of 2026-12-20: a desktop call the owner was
  asked about is checked against keygate's window again once they
  answer (asked afresh, the call already counted as under way); desktop
  calls under way hold a `spend_checkout` back, and none
  starts while one runs; a `spend_checkout` that got no answer holds
  desktop control as one that answered `opened`; one question about the
  window at a time, its answer shared, an unsure one kept longer each
  time; spendmcp found through more launchers (`npx -p`, `uvx --from`,
  `uv run`, `pipx run`, `python -m`, `node -r`, `timeout -s`, `env -u`,
  a path with spaces), never by a script of another name in a spendmcp
  folder, and never run as `cmd checkout-status`; hand-over files swept
  hourly; more public suffixes (`co.at`, `com.tw`, `webflow.io`,
  `gitlab.io`, `bigcartel.com`); the cookies read for a hand-over zeroed
  in memory once written. A card number in a picture is found broken
  over lines, with no-break or narrow spaces, en dashes, dots, three
  spaces, full-width digits and more look-alike letters; an IBAN (as
  long as its country's are, so a card right after it still counts) or
  years in a row no longer count as one.
- A card number in a picture counts only when it is written as cards
  and forms write one (13 to 19 digits, starting with 2 to 6, every
  group but the last of 4 digits or more: 4-4-4-4, 4-4-4-3, 4-6-5,
  4242 4242 42424242, one run): calendars and tables of numbers were
  kept back as cards before. Letters a reading puts for digits (O, o,
  l, I, |, Z, S, B) count as digits, or at a run's end as a border.

### The companion programs

- `/setup mail` writes `log = mail-sends.jsonl` into mail.ini: mailmcp
  counts its 30 sends a day from that log, so the limit no longer starts
  again each time harness renews a token. Run `/setup mail` again to get
  the line into a file written before.
- The servers harness reaches changed in what they declare and refuse
  (an audit of 2026-12-16): xmcp's reads and carcloud's `car_status` on
  a Tesla are no longer declared reads, calmcp moves or cancels an event
  with attendees only when the call says `notify_attendees: true`,
  smsmcp needs `log =` in its file, and deskmcp needs headsight 0.3.0 or
  headdesk 0.2.0. Each tool's README says the rest.
- yieldmcp (an audit of 2026-12-20): a `yield_stop` over MCP is recorded
  as soon as it arrives, so a run being answered makes no further move,
  and a `yield_start` sent before it can't undo it;
  confirmation waits 90 seconds by the clock, however slow the node; a
  transaction the node's preflight check refused (known by its code,
  -32002) holds nothing and isn't one of the day's moves; a signed line
  ahead of the clock says so; the record is read under a shared lock. A
  year's record reads in half the time and takes about its own size in
  memory, not ten times it, and a run no longer reads the whole record
  again before each move.
- paymcp (the same audit): a quantity change stops when the item is on
  another price than the amount was worked out on; a draft a customer's
  credit lowers can be finalised, and says what is collected; the bill
  watch says how many requests went to AWS at USD 0.01 each, and a
  provider's report past 20 pages, or one that says there is more and
  gives no next page, is said to be read only in part and left out,
  never kept for the day, and the month's line names a provider it is
  without; what a provider wrote leaves out
  zero-width and tag characters. `harness/rules` says that with
  `whitelist = yes` the Money page's `payrun_check` sends suppliers' tax
  numbers and accounts to Poland's list of VAT payers unasked.

### Malformed requests and answers (security)

- A malformed web request no longer ends harness. Any program on the same
  computer could end it with one, without signing in; a web page of
  another site could not. All of harness's own servers are covered (the
  desk and the apps, MCP, the phone, recall, the live voice, WhatsApp,
  the sign-in page).
- A plain `GET` without a body no longer ends harness on Linux and Windows
  while it serves MCP to other programs. 0.5.0 has this; no token was
  needed for it.
- A malformed answer no longer ends harness either: a page `fetch` opens,
  an MCP server or a provider could do that. It is now an error like any
  other failed request.
- A program that connects and then doesn't read its answer is let go after
  the time limit. Before, it kept its place for as long as it liked.
- keygate: the same three, and a request with a line break or another
  control character in its path or a header is refused. A program holding
  only a placeholder could hide a second request in one, which no `allow`
  line was checked for; a service that takes a bare line feed for the end
  of a line would have carried it out with the real key. A request whose
  body ends early is no longer passed on.

### Starting

- On Windows a sandboxed program that is talked to (an MCP server with
  `environment =`, a worker) has the sandbox's own drive letters, as
  commands have. Node programs need them: by real paths they stopped
  at `lstat 'D:\'`.
- Under WSL harness starts in about half the time: PATH is looked
  through once for the browser, yt-dlp, ffmpeg and gallery-dl, not
  once for each.

## 0.5.0 (2026-12-14)

A large release: 0.4.1 was the desk app and Telegram with one gate and
one log. This one reworks the gate and memory, makes the desk the way in
with a key of your own, and adds connectors, workers, goals and much
else. Most of what is new has met only stand-ins of the services it
talks to: the README's table "What has met the real thing" says which
parts are experimental.

### Before you upgrade from 0.4.1

Copy your data folder first (`%LOCALAPPDATA%\harness` on Windows,
`~/.local/share/harness` elsewhere). The first start of 0.5.0 changes
files in it. The upgrade from the released 0.4.1 was tried on a folder
0.4.1 made and used (against a stand-in model), not yet on one with
months of real use in it.

- `briefs.ini` and `tasks.ini` are moved into `triggers.ini`, the one
  place for schedules, briefs and event triggers. What ran and what was
  paused is kept.
- `[route]` (in builds of main after 0.4.1; 0.4.1 has none) is carried
  over to `[model]` (`private_model`, `private_for`, `hide`); the router
  is gone.
- Memory items keep their files. Pins, mention counts and the summaries
  by day, week and month are gone (the summaries' files stay in
  `state/summaries/`, no longer read); the items that lost a pin are
  named.
- Notes on people move into memory; birthdays stay. Keep-in-touch
  reminders stop, and the people they stop for are named.
- Medication reminders and the evening message become workflows; `/med`
  and `/evening` still work.
- What the upgrade did is told once in the chat and kept in
  `state/upgrades/notices.txt`. [The data folder](docs/data-folder.md)
  says how to go back to an older version; it was tried back to 0.4.1.

### Starting

- **A key of your own, asked at the start.** `harness init` asks which
  provider (Anthropic, OpenAI, OpenRouter, Ollama on this computer,
  omnigate); Enter takes the one whose key variable is set
  (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`), else Anthropic. No omnigate
  and no Telegram bot are needed for a first answer. Init and the desk app's "Set up" say where
  a key is made.
- **Venice** as a provider (`venice`, and a choice in `harness init` and
  the desk app's Set up) with its own models, which Venice says keep no
  prompt; harness turns off the system prompt Venice would add.
- The Anthropic model init writes is `claude-haiku-5-5`, with
  `claude-haiku-4-5` for helpers and memory.
- `harness doctor` is the full check and says in its first line whether
  `harness run` runs; `harness health` is the cheap one. A model the
  provider does not have is said at the first message.
- **For the first testers:** [Trying Gweyn Harness](docs/trying-it.md),
  an hour's walk through a first conversation, with what leaves your
  computer and how to remove everything.
- **Coming from Hermes:** `harness import hermes` brings over memory,
  skills and MCP servers, and lists the rest as a checklist.
- **Setup files:** `harness setup export` writes your settings as one
  file with no secret, state or memory in it; `harness setup import`
  checks every file, shows what it would change and asks. An import
  keeps your own programs (the voice player, yt-dlp and the other
  program paths, the media sandbox) and your privacy settings (`hide`,
  `private_for`, `private_model`, `[route]`); a tool it brings is offered
  only after `harness tool check NAME` passed here; an import that stops
  part way is taken back.

### The desk

- Bright and dark, the avatar small in a corner, sections that fold,
  Settings in tabs.
- The System tab changes the provider, the models and quiet hours.
  Settings list the connectors.
- A Changes tab shows what the agent changed about its own setup, with
  Undo where that is exact.
- Personalities are files; Alfie is the default.
- Progress shows during long turns, and `/stop` cuts off a model call.
- A question shows the exact call it is about, and words answer it as
  well as buttons. Editing your message changes the turn.
- The shown name is Gweyn Harness.

### The gate

- It asks less for what is plainly safe, and **Always** gives a lasting
  yes, written as a rule you can read.
- **Text you did not type is not obeyed.** After the agent has read a
  page, a file, a command's output, a mail or an MCP result, a page read
  asks (an address can carry data out), a sandbox command changes only a
  copy of the workspace, and memory, notes and household changes ask.
  Files written after such text stay marked in later runs.
- **Money tools are asked every time** and never run unattended. Budgets,
  caps and totals are gone: one question per payment replaces them.
- A tool its server marks as needing a person is asked every time.
- A sandbox can reach only the hosts you list (`network = hosts`); MCP
  servers, workers and media programs run in one.
- On Windows too: a sandbox there reaches the hosts its environment
  lists, through its door, and nothing else (before, such an
  environment's commands were refused there), and a sandbox command
  after text you did not type runs in a copy of the workspace, as on
  macOS and Linux (before, it was asked).
- `harness audit` puts the calls a hostile page would ask for to the gate
  as your own rules, grants and services set it, and lists any that would
  run unasked. `harness doctor` has a line with its count.
- `harness receipt` gives one tool call's log lines, signed with a key
  the install makes; `harness receipt verify` checks one.
- `/reach` says what the agent can reach and what runs unasked.

### Self-change

- A record of what the agent changed about its own setup (`harness
  changes`, the desk's Changes tab), with undo where that is exact.
- **Standing permissions:** a `standing.ini` you write lets the agent add
  a fitting trigger, save a skill, add a goal or save a tool it wrote
  without a question, counted per day, told to you and undoable.
- **Goals:** `goals.ini` says what you want reached over days; the agent
  works on each in runs of its own and keeps notes between them.
- **Tools the agent writes** are saved only after their check passed in
  a sandbox, and run only in one: where no sandbox can start, they are
  refused.
- A goal can't be named `day`, and an MCP server can't be named `own`.

### Memory and conversations

- One capped memory, found by the words of your message (BM25), with
  optional embeddings. Chinese, Japanese and Thai text is found too.
- History is ranked the same way and can be paged.
- Conversations are kept on disk and continue after a restart.
- A memory can be corrected in place: `/correct ID TEXT`, and the agent's
  `remember` with `replaces`. The item keeps its id and says the new
  text; what it said before is gone from the item's file, the word index
  and `vectors.txt` (it may still be in the conversation, the question
  you were asked, the chat's messages and the log). Before, a correction
  was a second item beside the first. After text you did not type, a
  correction by the agent is asked every time, whatever your rules and
  grants say, and refused where nobody watches.
- Lessons (experimental): one sentence on how you want the agent to
  work, in every later conversation before what is known about you,
  whole and outside `[memory] max_bytes`. You type one with `/lesson
  TEXT`; when you correct the agent it proposes one, and you are asked
  every time; it keeps the sentence you approved and nothing else. At
  most 30 of 400 bytes, `/forget ID` drops one.
- Your own conversations show the agent your goals that are not reached
  yet, each with its last note (4 KB in all at most), so a talk about one
  starts where its last run left it and what the talk changes can be
  noted for the next run (`goal note`). A private conversation gets no
  goals and notes nothing.
- One conversation for every subject (experimental): a new subject
  needs no new chat. The agent files each turn in a matter, a request
  carries the turns of the matter in front, those filed in no matter
  (a conversation's history from before matters among them) and a line
  for each other matter, and each matter is summed up on its own. A turn
  starts at most one matter; one closed to make room is summed up first,
  and a turn that fails or ends private changes no matter. `/matters`
  lists them; `[chat] matters = off` gives one line of turns as before.
- One switch for private conversations (`/private`), and a
  `private_model` on your own machine that such conversations go to and
  nothing else.
- Quiet hours send silently instead of holding posts.

### How the agent talks and acts

- Your principles: `/principle TEXT` keeps what you stand for
  (`principles.md`), and the agent decides by them in your own
  conversations.
- The agent's promises (experimental): what it says it will do later is
  recorded with a time and stays in front of it until it is kept, moved
  or dropped. You are told of a move or a drop with its reason, and once
  when a promise passes its time. `/promises` lists them, `/promise drop
  ID` releases it from one, `[chat] promises = off` switches it off.
- Putting things in order (experimental): `/order` has the agent go
  over what is open on record (its promises, your goals, the
  conversation's matters, the inbox) and report in a few lines: what it
  closed itself, what is for you to decide, what is in order.
  `[chat] order_days = N` makes it regular, every N days by day; off
  unless you set it.
- How the agent writes to you (experimental): it is told what a reply
  is (the result first, plain sentences, as long as the question needs,
  a question or an offer only when something hangs on it, no agreeing to
  please), and reminded in a line with each message. Harness counts the
  shape of its replies in numbers (`/record`). `[chat] voice` and
  `[chat] reply_counts` switch them off.
- Replies tidied (experimental): before a reply is posted, harness
  deletes a stock opener ("Great question!"), a stock sign-off ("Let me
  know if you need anything else.") and heading marks. It only deletes,
  never a question about what to do; `[chat] tidy = off` stops it.
  `persona.md` takes `length`, `lists` and `emoji` for how you like
  replies.
- What the agent has earned (experimental): harness counts your answers
  to its questions for approval. A call allowed 5 times on 3 days and
  not refused since is said so in its next question; Always stays yours
  to press, and harness adds no rule itself. `/record` shows the agent's
  record as harness counted it. The agent is also told to mark what it
  did not check (checked now, on record, or its belief).
  `[chat] earned` and `[chat] confidence` switch them off.
- Acting without being asked (experimental): in your own conversations
  the agent may take the next step unasked when it follows from what was
  done or is on record, never from a guess at what you think. Small and
  undoable steps only, said in a line afterwards, and decided by the
  gate as any other. `[chat] initiative = off` switches it off.
- Talking back (opt-in, experimental): with `[chat] objections = on` the
  agent says so before it does what it thinks is a mistake, once, with
  its reason and what it would do instead; then the decision is yours.
  `/objections` lists what it objected to and what you decided, and
  `/objection ID right|wrong` is your verdict. The same objection is
  made twice at most.

### Services

- **Connectors:** a directory of 67 services (GitHub, Notion, Linear,
  Gmail, Google Calendar and Drive among them) and one step to connect:
  `harness connect NAME`. Their reads run without a question until the
  agent has read text from elsewhere.
- MCP: `harness mcp add` and `mcp import`, tool search, pictures in
  results, retries, sign-in from the chat. `mcp import` writes no url
  that holds a secret.
- **Planners** (with planmcp): public transport, routes, opening hours,
  weather and holidays from free services, six planner skills and a
  morning commute watch.
- **Documents:** PDFs and images read, files that come in, PDF forms
  filled.
- **Downloads:** a `download` tool that saves media with yt-dlp and
  gallery-dl, in a sandbox.
- **Desktop use** (with deskmcp): a headless Linux desktop, or a Mac's
  screen, as tools.
- A website's card can be added with `harness trigger add CARD`.
- Cases: the owner's tasks with replies matched, fees with a cap, and
  company agents attached to a case.

### Ways in (experimental)

- **Your editor:** `harness acp` makes harness an agent of Zed or another
  editor that speaks the Agent Client Protocol.
- **WhatsApp**, through Meta's Business Cloud API, beside Telegram.
- **iMessage** on a Mac, through its own Messages app and an Apple ID of
  harness's own: iMessage only, one-to-one chats, questions answered by
  number (`[imessage]`, docs/imessage.md).
- **A voice on this computer**, and in the house through Home
  Assistant's speakers.

### Helpers and workers (experimental)

- Jobs: a task handed off for later, with a check that says what done
  means.
- Workers: other coding agents (Claude Code, Codex, Gemini CLI and
  others) over the Agent Client Protocol, each in a sandbox and a home of
  its own, signed in with its own account.
- Races: one task to several workers, compared, and you keep one.

### The home butler (experimental)

- Setup by chat for escalation, mail (Gmail and Outlook with your own
  OAuth client) and the calendar.
- Routines in plain words, one household tool, members' own memory and
  reminders.
- An errands skill over the tools harness has, in place of built-in
  whole errands.
- Parcels past their time are followed for every carrier.

### Files and tools

- `edit_file`; `read_file` with an offset and a limit; `write_file` can
  append.
- Model calls are retried, and turns can run longer.
- Settings names are read in any case, one reader for all settings
  files; what harness does not read is skipped and named.
- Fewer wake-ups when idle.

### Removed

- Reorders from a shop, and built-in whole errands.
- Memory's summaries by day, week and month, pinning, the ranking by
  mentions and the memory keeper.
- The router (`[route]` places and rules).
- Budgets, caps and totals for money tools.
- vCard import, gift ideas and keep-in-touch for people.
- The digest at the end of quiet hours, and calendar busy holds.
- Workers of the den kind (a den is an MCP server now).

### Fixed

- The desk app removes its setup mark before it logs it; a declined
  request says so.
- A mail sign-in's long token is kept in parts on Windows.
- The log index survives a cut write and stays within 512 MB; an
  unfinished last line is not a broken chain.
- On Windows a sandbox's own access entries are not counted as its
  writes, and the data folder is found by both its names.
- On Windows a data folder that is a junction (or a link to a folder)
  is used as the folder it leads to; before, every command stopped with
  NotDir.
- An MCP server's tool list is read under its lock, with bounded lists.
- `chat` and the other commands that start the apps server end at once;
  before, each exit waited up to 200 ms for the desk's polling loop.
- `/meds` or `/evening` asked while the first start after an upgrade is
  still moving them waits for the move, and lists what was set (it said
  there were none).
- A message sent right after a reply is taken at once (it waited up to
  100 ms for the turn's progress thread), and a quick shell command
  takes a few milliseconds of harness's time, not some 60.
- On Windows a short wait takes the time asked: a sleep there ended at
  the system's next timer tick (about 15 ms), which made a shell call
  and a turn's end slower than on other systems.
- A member's reminder takes the offset of its own day across a clock
  change.
- `edit_file` keeps `\r\n` line ends as they are.
- A path under `~` is your home folder for every file tool: reading
  `~/notes.txt` asks, by the file's full path, and a write there is
  refused. Before, it was taken for a folder named `~` in the workspace
  (nothing outside was read; the file was "not found"). A file or folder
  named `~` in the workspace is `./~`.
- A stored secret's value that you type in a message, or in your words
  answering a question, goes to the model and into the conversation's
  file as `[secret:NAME]`, and you are told in one line. Before, only
  the log and tool output were masked.
- `harness init --provider venice` writes `mistral-small-3-2-24b-instruct`
  for helpers too, as the desk app does.
- `harness secret list` names omnigate's key only where omnigate is in
  use or a key is stored for it, and says that the bot token and the
  search key are optional.
- `harness doctor` has no line for a home or a car where no home butler
  is set up.
- `harness report` says where sending it is described
  (`docs/trying-it.md`, or `TESTERS.md` for a home butler).
- `/memory` says "had no items." when the last prompt had none.
- The comments `harness init` writes into `environments.ini` and `rules`
  say what happens now: your own runs' commands run in the sandbox, and
  after text you did not type every page read asks.

### Known

- The packages are not signed on Windows and not notarised on macOS.
- On Windows, programs written in Node do not run in the sandbox, and a
  sandbox command after outside text is asked, not run in a copy.
- On Ubuntu 24.04 the sandbox needs unprivileged user namespaces, which
  the system restricts by default.
- [Limits](docs/limits.md) has the rest.

## 0.4.1 (2026-11-27)

- MCP for other agents: Hermes connects. A foreign protocol version on
  `initialize` is answered with the version harness speaks.
- Desk: a message written before pairing is answered in the
  conversation; Send is off until the page is ready; a long conversation
  gets more room.
- Desk app: a "Private model" part in "Provider and key…" for a server
  of your own that takes no key, like Ollama.

## 0.4.0 and earlier

See the [releases page](https://github.com/Legatia/zigworks/releases).
