# Folders and environments

## Folders

`folders.ini` in the data folder gives workspace folders roles: who may
read, write and start commands in each, the variables its commands get,
and which folders keep snapshots. `harness init` writes it with `[/]` and
`snapshots = on`: the whole workspace keeps snapshots, so a run's changes
can be undone. Without a section (or without the file) it is the same:
snapshots of the whole workspace, no roles, the rules alone decide.
`snapshots = off` under `[/]` keeps none.

```ini
[/]
write = agent:main

[notes]
write = owner

[work/shop]
run = agent:main
vars = STRIPE_KEY:stripe-test, DATABASE_URL:shop-db
snapshots = on
skip = node_modules, *.log

[private]
read = owner
```

A section is a folder inside the workspace, written from it (`work/shop`;
`\` works on Windows), or `[/]` for all of it. `read`, `write` and `run`
list who may: `owner`, `schedule:NAME`, `agent:NAME` for any definition
(`agent:main`, `agent:helper`, `agent:researcher`), `trigger:NAME`,
`workflow:NAME/STEP`, `app:NAME`, a kind alone for
all its names, `*` as in rules, or `none`. A folder without a key takes the nearest folder above
that has it; with none, that key doesn't limit. A run you or a schedule
started passes when `owner` or its schedule is listed; otherwise its
definition and every definition that delegated it must be listed (so
`write = agent:main` keeps its helpers out), and so must what started a
trigger's, workflow's or app's run. `read_file` needs `read` on the path,
and so does each file a `send` posts; `write_file` needs `write`, and
`shell` needs `run` where it starts.

The gate checks roles right after the hard limits. A refusal is final: no
rule, grant or answer lifts it, nothing is asked, and a scheduled run
doesn't list it as skipped. It says what to change: `folders.ini
[work/shop] write: agent:helper is not listed`. Paths are read as file
rules read them: `./notes/a`, its absolute path, a link into the folder,
and on macOS and Windows `Notes/A`, are `notes/a`; `notes2` is not in
`notes`. `/folders` shows the sections (variable names and the secrets
they come from, never values); `/access WHO` says where WHO may read,
write and start commands (`/access agent:helper`, `/access
schedule:NAME`, `/access agent:main trigger:NAME`, `/access
client:NAME`).

Roles bind harness's own file tools and where a command starts. On this
machine an approved command still runs as you and can `cd` anywhere (see
Limits).

### Where commands start, and their variables

`shell` takes `dir`, a folder in the
workspace to start in (default the workspace), read like a file path;
one outside the workspace is refused. The question shows it (`shell: make
test (in work/shop)`), rules match the command alone, and the gate and
tool lines carry `dir`.

`vars = NAME:secret, ...` gives commands started in that folder or below
those variables, from stored secrets (`harness secret add stripe-test`);
a nearer folder's variable of the same name wins. The values are masked
in all output like any stored secret, and never written to the
workspace. A command gets the value stored when it starts, so one you
change counts without a restart. A variable whose secret isn't stored refuses the command
before you are asked. `PATH`, `HOME`, `LANG`, `TERM` and Windows's system
variables can't be set, in any letter case. Only commands on this machine
get them.

### Snapshots

`snapshots = on` keeps a folder's versions (the newest 50, or as many as
the number given): one before a run's first call that can change it (a
`write_file` in it, or any `shell` command, since harness can't see what
a command changes) and one when that run ends; a helper's changes count
for the run that delegated it. The count is of versions: a snapshot that
found something changed since the one before it, or one you or the agent
took. A run that changed nothing in the folder takes no place, and its two
snapshots go when it ends (`/undo` of it says "Run 41 changed no files in
folders that keep snapshots."; the folder's newest snapshot stays, whatever
it is). So a run that changed files can be undone until 50 newer versions
of that folder are there, however many runs only looked: the snapshot taken
before it is kept with the one taken after it. Of runs that were cut off, with
no snapshot after them, the folder keeps no more than that number either, and
an undo or a restore that changed nothing (a full disk) pushes no version out. You take one with `/snapshot FOLDER
[LABEL]`, and the agent with its `snapshot` tool, of any workspace
folder. A folder's name may have spaces: `/snapshot my notes before the
trip` takes the most words that name a folder there is ("my notes"), and
the rest is the label; quotes say where the name ends (`/snapshot "my
notes" now`), and so does a backslash before a blank, in `/snapshots`,
`/changes` and `/restore` too. A folder inside one
that keeps snapshots can't set its own.

Not kept, and named in the snapshot: `.git` folders, `skip` matches (by
name or by path), symbolic links, files over 100 MiB, and what could not be
looked at or read when it was taken (a folder like that with all in it). When
the folder itself can't be read there is no snapshot ("No snapshot of notes:
it can't be read."). What a run does to
those goes unnoticed, and so does a file it wrote with the size, time and mode
it had: no line counts them, and a link the run made stays after `/restore`.
A folder over 20,000
files or 1 GiB gets none, and `/status` says why. A file is read again
only if its size or modification time changed, or if it was written, moved
or given other permissions since 2 s before the last snapshot. One that you
yourself may not read (000) goes by its size and modification time alone: when
another file with the same two is moved there and shut like that, the snapshot
has the old content for it.

`/snapshots [FOLDER]` lists them (id, time, why, run, definition, who
started it, files, changes, label). `/changes FOLDER ID` says which files
were added, changed and removed since the snapshot before. `/restore
FOLDER ID` puts the folder back (the last word is the id, so a folder's
name may have spaces: `/restore my notes 3`). Only whole folders go back:
asked for a file or a folder inside one that keeps the snapshots, the three
commands say which folder that is ("notes/one has no snapshots of its own.
It is in notes, which keeps them, and only the whole folder goes back:
/restore notes 121."). They name only a snapshot that has the file, since one
without it would delete it: "Snapshot 1 of notes has no new.md: it was made
later. The newest that has it is 4, and only the whole folder goes back:
/restore notes 4.", or "No snapshot of notes has cache/x: left out by skip." A path that is neither there nor in a snapshot is
told so ("There is no notse in the workspace, and no snapshot has it."). `/restore` is refused while a run is going or an app does something, it takes a
snapshot first, writes back each file that differs (whole beside its
place, then put in it; never
through a symbolic link, with the permission bits it had then), deletes files the snapshot doesn't have (those
it had left out stay, also what lies in a folder `skip` named then and
doesn't now: "2 files the snapshot had left out stay."), and says what it wrote and deleted and the id that
undoes it (one that changed nothing names none). A folder that is gone is made
again; where that can't be, nothing is written: "Not restored: the folder is
gone and can't be made: not allowed." A file that can't be written whole (a full
disk) stays as it was, or stays away, and is named with why: "Not put back:
big.bin (the disk is full)."; the same `/restore`, or `/undo RUN`, puts it back
once there is room. One that something else changed or made after that first snapshot,
while the files were written, stays too ("changed while it was being put back;
left as it is", or "changed meanwhile; left as it is" of one that was to be
deleted; harness looks right before it puts the old file in its place and right
before it deletes one, and
what changes within that one moment is not seen; on Windows, with NTFS, no
program can open the file for writing within it, but one can still move another
into its place), and a kept
copy that is damaged is not put back ("its kept copy is damaged"). A folder whose
permission bits could not be set back is named with a `/` at its end. In a folder that takes no new file (read-only), a file that
stands there is put back all the same, and so is a file of a folder that was
read-only when the snapshot was taken: harness lets the folder's owner write in
it for that moment and takes that back. A file in a folder that isn't yours to
change, and one that a new file can't be like (another account's, or with an
attribute or access list harness may not give), is not put back, and named with
why. Killed while it writes, harness can leave a file `.harness-tmp-` and 16
hex digits beside the place; the next snapshot, undo or restore there removes it,
and it is never kept as yours. Killed while it has a read-only folder opened up,
it leaves that folder writable for its owner. One that was to be deleted and couldn't be is "Not removed:
sub/made (in use or not allowed)." A file that the snapshot taken first leaves out (a `skip` line
added since, a file grown over 100 MiB, one that can't be read) is not written
over, since no snapshot has what it holds now: "Left as they are: big.bin
(over 100 MiB now), cache/ (left out by skip now)." One of those that isn't
there now is written back. Before the first of a database file and its `-wal`,
`-shm` and `-journal` files goes back or is deleted, harness looks at all that
are to: when one was changed after that first snapshot, is locked, can't be
deleted, or has no kept copy any more, all of them stay ("another file of its
database changed meanwhile; left as it is", "another file of its database can't
go back; left as it is"). What shows only while they are written (a full disk, a
file of another account, a damaged copy, a program that writes into one just
then) can leave them apart: once one failed those not yet done stay, the answer
says what went back and what didn't (the first 20 of each by name; in a shared
conversation how many), and the `/restore` at its end puts all of them back as
they stood. What a program writes into one that went back already is not looked
for. Only you restore; no tool does. The CLI does the same:
`harness snapshot list FOLDER`, `take FOLDER [LABEL]`, `changes FOLDER
ID`, `restore FOLDER ID`.

The store is `snapshots/` in the data folder, out of every file tool's
reach: each content once in `objects/`, a file a snapshot in
`folders/KEY/ID`. Snapshots past a folder's count go, and the oldest while
all of them hold more than `[limits] snapshot_mb` (default 5120; each
folder keeps its newest); content no snapshot names is deleted at start
and after each run. While a snapshot, or a folder of them, can't be read
(another account's, after a command with sudo), nobody knows what it names:
no content is deleted then, also past that limit, and its folder's snapshots
all stay; the other folders keep to their count. The log's `prune` line and
`harness doctor` name it. Where the file system can share blocks (APFS on
macOS, btrfs, XFS made with reflink, ReFS and Dev Drives on Windows) an
object is a clone that takes no space until the file changes; elsewhere,
and for a file made unchangeable (`chflags uchg`), it is a copy.

### Undo

A run that changed files in folders that keep snapshots ends its message
with a line like "Changed 3 files in notes/ and site/." and an **Undo**
button: the chat reply, a task's or trigger's post, or harness's own line
when the run ended on a limit or an error, or you stopped it. In the terminal `/undo RUN` is
printed under it instead (RUN is the run's number in the log), and so it is
in the desk's chat after a restart, while the run can still be undone. A run that
posts nothing (a task's NOTHING, a workflow's agent step) gets no button;
`/undo RUN` still undoes it. A run that harness's own stop ended says what it
changed in the desk's chat after the next start; one that was going when
harness was killed says there which folders it may have changed files in.
Whether it did is seen once, at the first start after that, by comparing the
folder with the run's "before", and kept in the log, in the run's line "Cut
off: harness stopped.": what you change there later is never put down to that
run. A folder that isn't there at that start (a
volume not mounted yet), can't be read or is empty is looked at again at the
next. By then nobody can tell whose the changes in it are: back as it was,
nothing is said of it; else it may have, and no `/restore` is named. While it is
empty the `/restore` is named, since nothing of yours can be lost by it.
A command of that run may still be going on Linux and macOS (`/stop` ends it,
see [The gate](gate.md)). Until it is over, the folder isn't judged unchanged,
and `/undo` and `/restore` there do what they do and add "A command of run 42
is still going there; /stop ends it."; what it writes after a `/restore` isn't
taken back by that.
A background job takes no snapshots, so `/undo` has nothing for it.

Undo undoes that run's changes file by file, from its "before" and
"after" snapshots (a helper's changes are its run's): a file as the run
left it gets its old content and permission bits back, one the run made is
removed, one it removed is made again. A file changed since the run (by
you, a program or a later run) is left as it is and named ("notes/a.md
changed since; left as it is"). Of a database file and its `-wal`, `-shm` and
`-journal` files all are left when any of them changed since; what can still
set them apart is said at `/restore` above. Before it writes, Undo takes a snapshot of each
folder it writes in, so `/restore FOLDER ID` takes the undo back; the
reply names it. A folder the run removed is made again.
A file comes back with the permission bits it had (a key that only you could
read is yours alone again, from its first byte on; a read-only file is
read-only), and so does a folder that is made again; a file whose bits alone
changed counts as changed. One that the run took every permission from (000)
can't be read, so nobody knows whether it is as the run left it: "changed since;
left as it is". From a snapshot taken before 0.5.2
it is the executable bit alone, and on Windows there are none. A folder that is
there keeps the bits it has now. A file that is still there keeps its owner and
group, its extended attributes and its access list as they are now, so a list
that the run put on a key stays on it and lets in whom it names; a file that is
gone comes back without the list it had. On macOS and
Linux it is a new file in the old one's place, so its creation date, file flags
such as "hidden" are not kept. Where only its group can't be given (a file made in
/tmp and moved here has the group `wheel` on macOS), it gets the one the system
gives a new file, whose members may then do no more than everyone: 640 becomes
600, 664 becomes 644 (and the undo of an earlier run then finds it "changed
since"). The members of the group it had count as everyone then: with bits that
gave that group less than everyone (604) they can do more than before. A file
that the run deleted, or put another file in the place of, comes back with the
bits it had and with the group the system gives a new file, since a snapshot
keeps no group. Its group bits are for that group then: 640 of `wheel` comes back
as 640 of the folder's group on macOS, there mostly `staff`, which every account
of the computer is in. On Windows the new file gets the old one's
access list before anything is written into it, then its attributes, creation
time, compression and other streams, not its owner, and takes its place in one
rename. (A low integrity label goes where
harness can't set it.) There a file that a program has open for writing is
neither replaced nor deleted: "Not put back" or "Not removed", "in use or not
allowed". Harness waits a moment for it to be closed, and a little longer once
it is, since its program may be saving it then: what it saves stays. A read-only
one is not replaced either, nor one that is encrypted
(EFS) where a new one is not. Putting files back was tried on Windows 11 with
NTFS; deleting them was not tried on Windows yet, and neither was with exFAT or
FAT32, on a network share or on a full disk.
Another name of the file (a hard link) keeps what it
had. Files snapshots don't keep (`skip` matches, `.git`,
symbolic links, files over 100 MiB) are not undone, also when that came after
the run ("Left as it is: notes/cache/ (left out by skip now)."), and nothing is
written through a symbolic link. Undo and `/restore` reach what they write,
delete or change the mode of from the folder itself, one folder at a time, so
a link that a command still running puts in a folder's place meanwhile is not
followed either (Linux and macOS; on Windows they look first, then open).
A snapshot is taken the same way: it reads no file through a link, and a
folder that is a link by the time the snapshot comes to it is named as one and
not gone into. What the snapshot before a run had left out (a link then, a
file it could not read or one over 100 MiB) is not the run's to take back:
"Left as it is: notes/linked/ (not in the snapshot taken before the run)."
A database of which it had left a part out stays whole, with its `-wal`,
`-shm` and `-journal` files ("its app.db-wal is not in the snapshot taken
before the run"). A link the run put in a file's place is named
with the way back: "notes/e is a link now; not undone. /restore notes 8 puts
the whole folder back as it was before the run.", and what goes back with it;
where it is a database's `-wal`, the database stays too and is named ("its
app.db-wal is a link now").
Only files in the workspace are covered:
databases reached through an MCP server or over the network keep what the
run did to them.

Undo is refused while a run is going or an app does something, as `/restore`
is, and what an app starts meanwhile begins once it is over; and once the run's
snapshots were pruned ("Too old to undo: its snapshots were pruned."). A run
without an "after" can't be undone, since what it changed isn't known: "Can't
be undone: harness stopped before it kept what the run changed.", or "no
snapshot was taken after the run", with the reason the log has ("over 20000
files"). Nor can one without a "before" ("no snapshot was taken before the
run"). Where files had changed when harness started again, the answer names
the `/restore FOLDER ID` that puts the whole folder back as its "before" has
it, and that one's time: everything changed there since goes back too, yours
and later runs' as well, and files made since are deleted. Where none had, it
can't say that the run changed nothing: "Not known what run 41 changed: no
snapshot was taken after it. /restore notes 8 puts the whole folder back.",
with the same words on what goes back too.
Only your press counts, in a group too. The button carries the run's
number and an HMAC of it with the log's key (`state/log-key`), so nothing
is kept for it; a press whose HMAC doesn't match is out of date. Pressed,
the message is edited with the outcome, in Telegram and on the desk,
wherever you pressed; while a run is going, it says so and the button
stays. A second press ("Run 41's changes are undone already.") is told so
and edits nothing. A run undone whole stays undone, whatever later undos do
with the same files, until a `/restore` puts a folder back to a snapshot that
has its changes (harness reads it in its log's last 4 MB). What an
undone run had made does not come back with a later run's undo, in whatever
order you press, while run 41's own snapshots are kept (once they are pruned,
nobody knows what it made): when run 41 made a draft, run 42 removed it and run 41 is
undone, the undo of run 42 says "notes/draft.md was made by run 41, which is
undone; not put back." and leaves it away; a file run 41 had changed goes
back to what it was before run 41. A run whose undo found nothing left to
put back ("undone already") counts as undone for this too. This is only for
a run you undid after the later run had begun: what you, or another run,
made again after an undo is not the undone run's, also with the same words,
and the later run's undo puts it back as it found it. The
desk says it under the message. An undo that puts back a part of the run
writes what it did, and what it left and why, into the message, and the
button goes; `/undo 41` tries the rest. One that puts back nothing while
something is left (a file changed since, say) says why, and the button
stays. Once nothing of it can be undone any more (its snapshots were
pruned), the next press writes that into the message, and the button
goes. `/undo` undoes the newest run with changes in the conversation you
send it in (the run's button goes too). When a newer run there may have
changed files and can't be undone, nothing is taken back: "Run 16 can't be
undone: harness stopped before it kept what the run changed.", with its
`/restore`, and "/undo 14 takes back the run before it." That ends once its
folder was put back to that run's "before" or an older one, or a newer run
has changes. `/undo RUN` undoes that run, and `harness undo RUN` does the
same from the command line (refused while `harness run` holds the folder,
like `harness snapshot restore`).

## Environments

Two places for commands are built in: the workspace on this machine
(`host`), and a sandbox (`sandbox`: the workspace read-write, no network,
no home folder), where your own runs' commands run when a sandbox can run
here, and the commands of runs nobody watches always. A command in a
sandbox without the network runs without asking you. Once the run has
read outside text or any text you did not type (a file, a command's
output, a household list), such a command works in a copy of the
workspace made for it, and what it changes is not kept unless a rule or
grant allows the command, or you allow it when it is run again with
`keep: true` (see The gate; a run nobody watches can't ask, so it is
refused there). A run nobody watches starts with your words and works
in the workspace until it reads such text.

That copy is made for each such command and dropped after it: cloned
where the file system can (APFS, btrfs, XFS, ReFS, Dev Drives), so it
costs next to nothing; on ext4 and other file systems without clones it
is a full copy of the workspace each time (all of its bytes, written to
disk), which takes time and space in proportion. A workspace larger than
2 GB is not copied, and the command is not run (it says why, and how to
ask you to run it in the workspace). `environments.ini` (optional) names
more, and says otherwise:

```ini
[box]
kind = sandbox
workspace = rw           ; rw | ro | none | copy (see Try in a copy)
network = off            ; off | on | hosts (below)
read = /opt/tools, ~/go  ; more folders it may read

[default]
env = host               ; a run's environment unless named below (unset: sandbox for your own runs where one runs here, else host)
unattended = sandbox     ; the same for runs nobody watches

[use]                    ; runs started by these always run there
schedule:backup = host
```

**Runs nobody watches run in a sandbox.** A schedule's run, a trigger's
and a workflow's (its agent steps and its tool steps) can't ask you
anything while they run, so their commands run in `sandbox` unless
something names another place: a `[use]` pin, the workflow step's `env`,
the definition's `environment`, or `[default] unattended`. Such a run
can't pick this machine itself: its shell tool doesn't offer `host`, and
a call that names it is refused. To keep one routine's commands on this
machine, pin it (`schedule:backup = host` under `[use]`); `unattended =
host` under `[default]` keeps them all there, as before this default.

**Your own runs run in the sandbox too**, where one can run here: their
commands run there unasked, with the workspace and without the network
or your home. A command that needs either (`git push`, `npm install`)
names `env: host` and is asked, as every command on this machine is.
`env = host` under `[default]`, a `[use] owner = host` pin or a
definition's `environment: host` keeps them on this machine (asked, as
before); where no sandbox can be made they stay there. Your household's,
a room's and an app's runs stay on `host` unless you say otherwise.

Write your own `[sandbox]` section to change what routines run in
(`network = on`, say); it replaces the built-in one and must be `kind =
sandbox`. Only commands run in an environment: fetches, MCP tools and
the rest are harness's own calls, here as everywhere.

Where no sandbox can be made (Linux without bubblewrap, for one), those
commands are refused, never run on this machine instead: each refusal is
in the log and kept as a skipped item with the reason, and `harness
doctor` ("Routines' commands") and a line at start say how to fix it:
install bubblewrap, or set `unattended = host`.

At the first start after this default, an install whose rules or grants
let routines run commands on this machine is told once that they run in
a sandbox now, with the `[use]` line that keeps each on this machine.

A sandbox runs a command on this machine with the workspace (read-write,
read-only or not at all), a home of its own kept between commands
(`state/env/NAME/home`) and the system's programs, and without the rest
of the data folder, your home, any secret or the network unless `network
= on` (outside hosts; on Windows never this machine or the local
network; on macOS never this machine). A stop, the time limit and the
command's end end everything it started (on macOS, all that stays in its
process group). On Linux it is bubblewrap (`bwrap`, which you install);
on Windows an AppContainer, with access to its folders given to it on
first use, in a job object; on macOS `sandbox-exec`, which comes with
the system, with a profile written for each command. A sandbox that
can't run here refuses the command; it never runs on the host instead.

On macOS a sandboxed command reads the system's folders (`/usr`, `/bin`,
`/sbin`, `/System`, `/Library` but its Keychains, `/opt/homebrew` but
its `var`, `/private/etc`) and the developer tools `xcode-select` names,
so git, make, cc and python3 run; programs elsewhere, in your home for
one, need `read =`. It writes only to the workspace (when `rw`), its
home and its own temp (`state/env/NAME/tmp`, as TMPDIR); `/tmp` and your
own temporary folder are out of its reach. Never, even inside a `read =`
folder: the data folder and the Keychain (its services and its files).
Nor the terminal, programs that run as another user (`ps`, `sudo`), or
other processes but its own (it can see their command lines, not signal
them or read their environment). With `network = on` it connects to other
machines, those on your local network too, never to this one
(127.0.0.1 or any of its addresses), and it can't listen; names resolve
through the system's resolver (`dig` and `host` don't work).

**Only some hosts: `network = hosts`.**

```ini
[api]
kind = sandbox
network = hosts
hosts = api.example.com, *.example.org, git.example.net:8443
```

The sandbox then has no network of its own. Outside it, harness runs a
small forward proxy for that one command or program (its door), and
the programs inside are told about it in `HTTP_PROXY` and `HTTPS_PROXY`
(lower case too; `NODE_USE_ENV_PROXY=1` for Node's own fetch). The door
takes `CONNECT host:port` (https) and plain http requests, lets through
the hosts of the list and refuses the rest with 403 and the reason:
"harness: x.com (port 443) is not in the hosts of environment api
(environments.ini)". A program that ignores the proxy variables reaches
nothing. An entry is a name, `*.name` (the names below it, not the name
itself) or an address; without `:PORT` it allows ports 443 and 80. `*`
alone is not taken (that is `network = on`). The door looks up the name
itself and never connects to this machine, a link-local address (the
cloud metadata address among them) or a multicast one, whatever the name
leads to; an address on your local network is reached when you listed
its name. Each connection is a line in the log: `"kind":"env"`,
`"event":"connect"`, the environment, the run (`run 41`, `job 3`, `mcp
weather`), the host and port, and whether it was let through. On macOS
the door listens on 127.0.0.1 and the sandbox's profile allows that one
port; on Linux it listens on a unix socket bound into the sandbox, and a
small relay inside (`harness net-relay`) passes 127.0.0.1:3128 there to
it. On Windows the sandbox reaches no port of this machine, so the door
has a named pipe that only that sandbox may open, and the relay inside
(a copy of harness in the environment's folder, `relay`) listens on a
free port of 127.0.0.1, names it in the proxy variables and passes it to
the pipe. A connection there ends both ways as soon as one side has sent
all it had (a pipe has no half-close). Tried on Windows 11 with `curl`;
a worker in such a sandbox was not tried.

`/envs` lists them and whether each can run here; `/env check NAME` runs
a few probes inside a sandbox and says what it can read and write and
whether it reaches outside; `/env rm NAME` removes an environment's
home, its snapshots (`env:NAME`) and, on Windows, its AppContainer and
the access it was given. CLI: `harness env list`, `env check NAME`, `env
rm NAME`. Names: a-z, 0-9, `-` and `_`, up to 32.

A remote runs commands on another machine with a POSIX shell (Linux,
macOS, BSD) through this machine's OpenSSH:

```ini
[buildbox]
kind = remote
host = agent@10.0.0.5    ; port = 22
dir = /home/agent/work   ; where its commands start
```

`harness env key NAME` makes its own key (in `state/env/NAME`, never
yours), prints the line to put in the remote's `~/.ssh/authorized_keys`
(`restrict`: no forwarding, no terminal), then asks the remote for its
host key: compare the fingerprint with the machine's own and type yes,
and only that key is accepted from then on. Harness's ssh reads no
config file and uses no agent or password. A stop or the time limit ends
ssh here, and the command and what it started end there. `/env check
NAME` runs one command on it; `/env rm NAME` removes its key and the kept
host key.

**Where a run's commands run.** The first that applies: a `[use]` pin
over what started the run (`owner`, `schedule`, `trigger:NAME`,
`workflow:NAME/STEP`, `app:NAME`; a kind alone covers every name), a
workflow step's `env NAME` line, the definition's `environment`, then
`[default] env` (`[default] unattended` for a run nobody watches).
Helpers run where the run that delegated them does. The
shell tool tells the agent where its commands run; a run that is not
pinned may name another environment for one command (`env`; never
`host`, for a run nobody watches), and the
gate decides that as `shell@THAT`; a pinned run that names another is
refused before the gate. A command in an environment that isn't in
environments.ini, or whose sandbox or remote can't run here, is refused:
it never runs on the host instead.

Rules and grants are per environment: `allow shell@box *` allows in box
only, a plain `shell` rule applies everywhere, and "Allow 24 h" and
"Always" cover the command in the environment it was asked in. A question
says where: `shell in box (sandbox; workspace rw, no network): make test`.
Log lines of commands outside the host carry `"env":"box"`. Routines run
their commands unattended in a sandbox without the network (the built-in
one) with no rule, in the workspace until the run reads text you did not
type and in a copy of the workspace from then on, whose changes are not
kept unless a rule allows the command; in one with the network on, on a
remote or on the host, without a rule that allows one, a command is kept
as a skipped item with "Allow for this task". In a run that read outside
text or any text you did not type, files the agent wrote, and the files
a sandbox command changed in the workspace, make the next command ask
on the host and in a sandbox with the network on (in later runs too, until
you allow one); not in a sandbox without it (what it wrote reaches
neither the data folder nor the network), nor on a remote. A file a
sandbox command changed that programs read as settings (`.git/config`,
`Makefile`, a bare repository's `HEAD` or `config`) makes it ask in any
run. The workspace is compared before and after a sandbox command, up
to 20000 files; past that the folders tools fill (`node_modules`,
`.zig-cache`, `zig-out`, `target`, `.venv`, `__pycache__`, `dist`,
`build`) are left out and count as changed, and a workspace still past
20000 files counts as changed whole: every command on this machine
after a sandbox command then asks (one nobody watches is refused) until
you allow one. Each look costs about 0.2 to 0.5 s for 10000 files; it
is looked at again before each command on this machine only when ending
what the sandbox command started could not be confirmed (macOS, a
process still there after 1 s). An environment runs `parallel` commands
at once (2 unless set).

The agent can propose an environment, or a change to one, with
`env_save` (in runs you started from a conversation): you see the whole
section and the one it replaces and are asked every time; it is written
into environments.ini under a line saying who saved it and applies at
once. Never `host`, `sandbox`, `[default]` or `[use]`.

**Try in a copy.** `workspace = copy` gives each run in that sandbox its
own copy of the workspace, so it can change anything and run its tests
without touching your files:

```ini
[try]
kind = sandbox
workspace = copy
check = zig build test   ; optional: run in the copy after the run
apply = ask              ; ask | check (apply at once when the check passes)
copy_mb = 2048           ; a larger workspace is not copied
```

The copy is made at the run's first call that reads or changes files
(`state/env/NAME/copies/RUN`), cloned where the file system can (APFS,
btrfs, XFS, ReFS and Dev Drives) and copied otherwise; what folders.ini's
`skip` names is left out, `.git` is copied. The run's file tools and its
commands act on the copy; it never writes the workspace. When it ends,
the files that differ from the workspace as it was when copied are its
changes. With none the copy goes. Otherwise you get an inbox item, "Run
41 (try) changed 4 files in its copy", with the list, the check's result
and its last lines, and Show (what changed, 2 KB a file), Apply and
Drop. Apply takes a snapshot of the workspace first (where folders.ini
keeps them), then writes each changed file whose workspace file is still
as it was when copied; a file you changed meanwhile is left and named,
and the copy is then kept 7 days (its path is said). Nothing is written
through a symbolic link. Each run has its own copy, so several can work
at once.

**Windows sandboxes and their drives.** On Windows a sandbox sees the
workspace as a drive of its own (`W:\`, or the next letter down that the
machine doesn't use) and its home as another (`V:\`); a `workspace =
copy` run sees its copy there. cmd's own `dir`, `del`, `ren`, `copy`,
`move` and `cd /d` first ask a path's drive what file system it has, and
a sandbox may not open a real drive's root, so on the real paths they say
"Access is denied"; on the sandbox's own drives they work. The letters
exist only for the sandbox and what it starts: not in your Explorer, not
for other programs, and they are gone when the command ends. The real
paths still name the same files, for programs that are given one. A
program that is talked to (an MCP server with `environment =`, a
worker) has the drives as well, for as long as it runs: two letters
each, so with about ten such programs running the letters run out and
the next runs by its real paths.

Node needs those drives: it asks for the real name of every path it is
given, from the drive's root down, and by a real path that is refused
(`EPERM: operation not permitted, lstat 'D:\'`). On the sandbox's own
drives its scripts, `require`, `import`, child processes, home and
temporary folder work (tried with Node 22 on Windows 11). Two things
are still in its way: a script named by its real path
(`node D:\tools\server.js`) fails the same way, so name it from the
workspace (`node server.js`); and Node's own install folder is often
not readable by a sandbox (`C:\Program Files\nodejs` here gives app
containers no access, and only an administrator can change that), so
it has to be installed in a folder of yours that the environment may
read.

Harness gets those drives from Windows' Secondary Logon service (the one
behind `runas`), which starts each sandboxed command in a logon session
of its own. Where that service is switched off, sandboxes run as before
by their real paths: programs (git, python, a compiler; not Node), `type`,
`echo >`, `if exist` and the agent's file tools work, those six commands
of cmd's don't. `/env check NAME` says which it is ("cmd's own dir, del,
ren, copy, move: yes"). Starting a command this way takes a little
longer (some tens of milliseconds).

On Windows Server nothing in a sandbox can open `NUL`: `>nul`, `2>nul`
and `<nul` say "Access is denied", and so does a program that opens it
itself. Windows Server gives that device no entry for app containers
(Windows 11 does), and only an administrator could add one; harness
doesn't. `/env check NAME` says which it is ("NUL (>nul, 2>nul): yes"),
and where it is no the agent is told to leave output be or redirect to a
file.

The data folder inside a `read =` folder (`read = ~`) is refused on every
system; on Windows that makes the data folder stop inheriting access from
the folder above it (who may use it stays the same), and it stays so
after `/env rm`.
