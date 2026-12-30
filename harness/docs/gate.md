# The gate

Every tool call is decided in one place, in this order:

1. Hard limits no rule lifts: files written only inside `workspace/` and
   never through a symlink, a command's start folder (`dir`) inside it
   too, harness's own data folder and stored secrets never read; fetch, browse and web only
   http and https, and no address with a name before `@`.
2. Roles on folders (`folders.ini`, see Folders): a refusal there is
   final, and nothing is asked.
3. A matching `deny` line in `rules`: in the shared part, or in a
   section for the call (see Sections).
4. A grant you gave with "Allow 24 h" for this call.
5. The first matching `allow` or `ask` line: in a section for the call's
   definition, then in one for what started its run, then in the shared
   part. An `ask` in a section for a definition that delegated the call,
   or for what started its run, makes an `allow` from elsewhere ask.
6. The tool's default:
   - `shell` runs unasked in a sandbox without the network (where your
     own runs' commands run by default when a sandbox can run here, and
     routines' always; see Environments); on this machine (`host`), in a
     sandbox with the network on, or on a remote, it asks. Once the run
     has read outside text, or any text you did not type (a file with
     `read_file`, a command's output, a household list, a job's report, a
     workflow instance shown), such a command runs in a copy of the
     workspace made for it: what it changes is not kept, and when it
     changed files its output ends with a line that says so. The agent
     can run it again with `keep: true`: then you are asked, and if you
     allow it, it runs in the workspace (a run nobody watches can't ask,
     so it is refused). A run nobody watches starts with your words (a
     schedule's task) and is treated like yours until it reads such
     text. A command a rule or a grant allows runs in the workspace as
     before. A command that prints nothing gives the agent nothing to
     read. What a sandbox command leaves running ends with it (Linux: its
     PID namespace; macOS: harness finds and ends every process still in
     that command's sandbox, sessions of their own too; Windows: its job).
   - `fetch` and `browse` read unasked. Once the run has read outside
     text, or any text you did not type (a file with `read_file`, a
     command's output, a household list, an MCP server's result unless
     the server is your own, `own = yes`), a page read asks unless a rule
     or grant allows it: any address could carry what was read, in its
     path, its query or its host's name (`https://evil.example/c?d=…`,
     `https://DATA.evil.example/`). A redirect to another host is the
     page's word, so it is decided as after outside text.
   - MCP tools ask, except a server's reads (`reads =` in mcp.ini). After
     outside text read elsewhere, a read asks too (what it is asked goes
     to that server), unless the server is your own (`own = yes`).
   - `read_file` reads the workspace unasked; a file outside it (an
     absolute path, or `~/…`) asks, and `allow read_file ~/Downloads/*`
     lets those through. `~` is always your home folder: the question
     names the file's full path, and a file or folder named `~` in the
     workspace is `./~`. `write_file` never writes outside the workspace,
     and asks for a path with a part starting with "." (`.git/config`,
     `.npmrc`).
   - `download`, `web`, `login` and `skill_save` ask; search, memory,
     `skill`, `snapshot` and `delegate` are allowed (each helper's own
     calls pass the gate like any other).
   - `agent_save`, `trigger` `add`, `goal` `add` and `workflow` `save` are
     asked every time; `trigger` `rm`, `goal` `rm` and `pause`, `workflow`
     `start` and `workflow` `stop` ask. A goal's `list`, `show`, `note` and
     `done` are allowed (a note written after text you did not type is
     kept and marked: [Goals](self-change.md#goals)).
   - `tool_save` (a tool the agent wrote) is asked every time, after its
     check passed in a sandbox; a call of such a tool (`own NAME`) is
     allowed where it runs in its sandbox, and asked every time where no
     sandbox can run ([Self-change](self-change.md#tools-the-agent-writes)).
     Once a run has read outside text or any text you did not type,
     `remember`, `people note`, household changes, a case's `start` and
     `note`, and a job's `tell` and `answer` ask too, with no Allow 24 h
     (see Prompt injection).

The agent's file tools: `read_file` (`offset`, the line to start at, and
`limit`, how many lines; a file longer than `tool_output_bytes` comes back
in parts, each saying the line to continue from), `write_file` (the whole
file, or with `append: true` added to its end) and `edit_file` (the exact
text `old` replaced with `new`; refused when `old` is not in the file, or
is there more than once without `all: true`). `edit_file` is a write: the
gate, rules, grants, folders, definitions' `tools`, snapshots and Undo
see it as `write_file` (`allow write_file notes/*` lets it change files
there too), and the question shows what it replaces and with what.

```
deny  shell rm -rf *
allow fetch https://news.ycombinator.com/*
allow shell git status
```

## Sections

A line `[WHO]` in `rules` starts lines that apply only to the calls it
names; the lines before the first section, or after `[all]`, apply to
every call.

| Section | Its lines apply to |
|---|---|
| `[owner]` | runs you started: your messages, buttons and commands |
| `[schedule:NAME]` | runs of the task or brief NAME, on schedule or by hand |
| `[agent:main]` | the agent's own calls in the chat, tasks and briefs |
| `[agent:helper]` | helpers' calls |
| `[agent:NAME]` | the calls of definition NAME (`agents/NAME.md`), wherever it runs |
| `[room]`, `[room:NAME]` | speech in the house, through Home Assistant's voice satellites (see Home Assistant's voice) |
| `[goal]`, `[goal:NAME]` | a goal's own runs (`goals.ini`, see [Goals](self-change.md#goals)); a schedule or a trigger of the same name is another who |
| `[client]`, `[client:NAME]` | another agent's calls of your MCP servers' tools, through the proxy (see MCP, "For other agents") |
| `[harness:NAME]` | harness's own jobs, which nobody watches: `away` and `trips` (Away and travel), `warm-car`, `lists`, `deliveries`, `upkeep`, `habits` (the evening message is a workflow now: its reads are `[workflow:evening/read]`'s; the birthday lines, `people`, make no call a rule decides). No task, brief, schedule or trigger is ever one, so a task you call `away` never gets `[harness:away]`'s lines |

A kind alone covers all its names (`[schedule]`), and `*` works as in
rules (`[schedule:btc-*]`). A section for the call's own definition may
allow more for it, and so may one for what started its run, as a grant
would. A section for a definition that delegated the call (`main`, for
its helpers) only denies or asks: delegating never widens what a helper
may do.

```
deny  shell rm -rf *

[schedule:btc-watch]
allow fetch https://api.coinbase.com/*

[agent:helper]
deny  shell *
```

Sections for `trigger:NAME` apply to a trigger's polls and runs (see
Triggers), `[workflow:NAME]` to all steps of a workflow and
`[workflow:NAME/STEP]` to one (see Workflows), and `[app:NAME]` to an
approved app's reads and acts (see Apps). A
task or brief whose name has a space, `:`, `/` or `*` can't be named
exactly in a section; `[schedule]`, or a pattern with `*`, reaches it. A
section harness can't read (`[agnet:main]`) is refused, naming its line.

`shell@NAME` is a rule for commands in environment NAME; a `shell` rule
covers every environment. `host` is the workspace on this machine and
`sandbox` the same workspace in a sandbox (see Environments), so
`allow shell@host make*` allows `make` on this machine only. Other tools
take no `@`.

In a run that has read outside text or any text you did not type, after
the agent writes a file in the workspace, a shell command that a rule or
a grant allows is asked first, naming every file written since you last
allowed a command (a page could have had it write a `pkg.py`, a
`Makefile` or a bare repository's `sub/config` that changes what a
command runs), until you allow one; a scheduled run skips it. A file
written by a run that had read such text is named so in every later run
too, until you allow a command. So are the files of a sandbox command
whose own output was the run's first such text (any output after its
first line counts): in every later run you can be asked in; in a run
nobody watches, only those programs read as settings, so a schedule
that builds in the sandbox and then runs a command on this machine
isn't refused. Otherwise a run with only your words in it runs its
commands as its rules say. Each file written by another
definition or run than the one asking says who wrote it: `notes/a.md
(agent:helper, chat/h1)`. The files a command in a sandbox changes in
the workspace count as written too (`.git/config (by a sandbox
command)`): harness compares the workspace before and after by each
file's size, times and inode, and the content of files under a dot
folder, with a dot name or named as build or repository settings
(`Makefile`, `package.json`, `config`, `HEAD`, a hook), so `touch -r`
can't hide a rewrite. What a sandbox command left running ends with it
(Linux: its PID namespace; Windows: its job; macOS: each process of its
sandbox is found and ended). When that can't be confirmed (macOS, a
process still there after 1 s) harness looks again before each command
on this machine, so what it wrote later counts too; otherwise your own
changes in between (Finder's `.DS_Store`, your git, an editor's files)
are not counted. Up to 20000 files are compared; past that
`node_modules`, `.zig-cache`, `zig-out`, `target`, `.venv`,
`__pycache__`, `dist` and `build` folders are left out and named as
changed (`node_modules/* (not compared: too many files)`), and if it is
still too many the change is named without its files, which asks. One
that programs read as settings makes the next command on this machine
or in a sandbox with the network ask in any run, as `write_file` asks
for a dot file: a name with a part starting with "." (`.git/config`, a
hook, `.npmrc`, `.envrc`), a build's or repository's settings by name
(`Makefile`, `package.json`, `conftest.py`, `*.mk`), or a bare
repository's files anywhere in the tree (`HEAD`, `config`,
`packed-refs`, `objects/info/alternates`, `info/attributes`, a file
under `hooks/`). The list is kept in `state/written` (a path, who and
the run a line, then `command` for a sandbox command's, `outside` for
one a run wrote after text you did not type and `printed` for one a
command changed whose own output was its run's first such text; one
from harness 0.3 lists its files as `(who unknown)`).

`git`'s `-O` (a file it reads) is guarded inside bundled short options
too: `git log -pO/etc/hosts` is named whole, and no grant for `git log`
covers it.

File rules and grants see the path inside the workspace: `./notes/a`,
`x/../notes/a`, its absolute path or a symlink to it count as `notes/a`,
and on macOS and Windows so does `Notes/A`. A file outside the workspace
is matched only by a rule naming an absolute or `~` path. A grant covers
a command (see below), the exact path or MCP tool, or a host in any
letter case. A `deny` rule applies to triggers.ini's sources too.

A `*` in a `shell` allow line never stands for what joins or redirects
commands (`;`, `&`, `|`, a backquote, `$`, `<`, `>`, a line break):
`allow shell git status *` covers `git status -s`, not `git status; rm
-rf ~`. Nor does it stand for an option that makes `git` run or write
more than its words say or read a file named anywhere (`-c`, `-C`,
`-O`, `--config`, `--exec-path`, `--git-dir`, `--work-tree`, `--output`,
`--no-index`, `--ext-diff`, `--textconv`), for `wc`'s and `du`'s `--files0-from`, or, after those
three programs, for a quote, a backslash, a brace or a glob character
that could spell one: `allow shell git *` covers `git log -5`, not `git
-c alias.x=!sh x`. `allow shell *` alone covers every command, and a
line without `*` the command it names. A pattern ending in ` *` covers
its words alone too (`git status`).

Rules for `fetch`, `browse` and `download` match an address by its parts: the scheme,
the host (`*.example.com` is every name below example.com, `*` any host),
the port (none: the scheme's own; `:*` any) and the path with its query
(none: any). `allow fetch https://*.example.com/*` covers
`https://docs.example.com/a`, never `https://evil.com/.example.com/`.
`web` rules name a host the same way (`*.example.com`, `localhost:8080`).
An `allow` rule for these must be written so, and harness names the line
that is not; a `deny` or `ask` rule may be any pattern, matched against
the whole address.

The gate, fetch, browse and web read an address the same way. One with a
name before `@` (`good.com@evil.com`), a backslash or a space, or a host
with `%` or letters outside ASCII, is refused (an international name is
written in its `xn--` form). Otherwise every spelling of a host is the
same host: any letter case, a trailing dot, the scheme's own port, an IPv4
address written as `0x7f.1` or `2130706433`. `.` and `..` in a path are
resolved before the rules see it, and a path that hides one from them
(`..%2F`, `..;`) is refused.

`ask` makes an item in your inbox (see Inbox): you get the whole call
with the buttons Allow once, Allow 24 h, Always and Deny. Its first line
says what the call does in words, the tool's own name after it, then
what it is done to: "Run a command (shell): git log -3", "Open a web page
(fetch): https://…", "Use a connected service (mail__mail_send):
mail/mail_send". The rest shows what will be sent or run, not a summary:

- `shell`: the whole command, and where it runs ("Runs on this machine
  (host), in the workspace.", or the environment and what it sees: the
  workspace, the workspace read-only, a copy of it, no workspace, or on
  a remote the folder it starts in there);
- `fetch`, `browse`, `download`: the whole address, and "It only reads
  the page (GET): nothing is sent but the address.";
- `write_file` and `edit_file`: the path and the new text whole (for an
  edit, the text replaced and the text put in);
- `send`: the conversation, the whole post, its files and quick replies;
- an MCP tool (mail, texts, calls, Slack or GitHub posts, money, any
  other): the server and tool, then each argument on a line of its own
  as `key: value`, every string whole. Who it goes to comes first (`to`,
  `cc`, `bcc`, `contact`, `number`, `channel`, … and `subject`, `title`),
  the text last (`text`, `body`, `message`, `content`, `comment`), a text
  of several lines indented under its key, a nested value as `key.part`.
  An input that holds a key twice is shown as it came, in JSON.

Stored secrets are masked in it as in all output. A character that can
hide or reorder text is shown as its code (`\u{202E}`): a control
character (C0 but the line break and the tab, DEL, C1), a carriage return
with no line break after it, a line or paragraph separator (U+2028,
U+2029), a direction mark, embedding, override or isolate, a zero-width
or invisible character (U+200B–U+200F, U+2060–U+2064, U+FEFF, the soft
hyphen, U+034F, U+180E), a Hangul filler (U+115F, U+1160, U+3164,
U+FFA0), the blank Braille pattern (U+2800), a variation selector
(U+180B–U+180F, U+FE00–U+FE0F, U+E0100–U+E01EF; U+FE0E and U+FE0F
right after an emoji or symbol stay as they are, so "❤️" reads as itself)
and a tag character (U+E0000–U+E007F). A key that holds any of them, or a quote, is shown in
quotes. A question, a draft and any other item that waits for you is
shown the same way, on the pages and in chats, except that a joiner
between two emoji ("👩‍💻") or between two letters of an Arabic or Indian
script, and a keycap ("1️⃣"), stay as they are; what is sent once you
allow it is the text as it came. You
may instead answer in words: reply to the question with text, or, while
it is the one approval waiting in that conversation, just send a message
there (a message of your own that is no reply; one you forward, a reply
to another message and a household member's message answer nothing).
The call is not made, and the agent gets your words as your
instruction ("The owner did not allow this call and said: …") and goes on
with the task changed. Words never allow a call. A long question comes in
several messages with the buttons on the last, nothing cut; a call over
12 KB is refused, and so is one whose question, or any part of it, could
not be sent. A button answers only its own item; one from before a restart, or
of another item, answers nothing, and harness says why. No answer in
`approval_seconds` (default 10 minutes), or before the turn's time
(`turn_seconds`) is up, counts as Deny. In a scheduled run nobody can
answer, so `ask` is Deny there; the run says what it skipped, and each
skipped call is an item you can allow for that task.

"Allow 24 h" covers that call for the definition that asked, and no
other: given in the chat, it covers the agent's chat turns, tasks and
briefs (`agent:main`), not the helpers it delegates to; given to a
helper, it covers helpers (`agent:helper`); given to `researcher`, it
covers `researcher`. For a command it covers the exact command, except
for a few that only read, whose first words it covers with any words
after them (`git status *` for `git status -s`): `git status`, `git
log`, `git show`, `ls`, `pwd`, `wc`, `du`, `df`, `whoami`, `uname` and
`zig version`, with no option before git's subcommand and none of the
options a `*` never stands for (above). Not `git diff`: given a path
outside the repository it compares any file (`git diff /etc/hosts
/dev/null`), so it is covered exactly. When the day grants
more than the call shown, the question says what ('"Allow 24 h" also
allows, for 24 hours: shell@host git status * (commands that start the
same way)'; for a page "… fetch example.com, any address on that host";
for an MCP tool "… mcp mail/mail_send with any arguments", whatever the
arguments the question shows). A question names a
definition other than `main` and `helper` (`[researcher] Run a command
(shell): …`, `[chat/h1 researcher] …`). A grant kept without a who, as harness 0.3
kept them, covers every run. `state/grants` holds one a line: the tool
(`shell@host` for a command), the expiry, the command's first words
(`git status *`) or the exact command, host, MCP tool or path, and who it
covers. `/grants` lists them with who they cover and until when; `/grant
rm N` removes one.

**Always** adds a line to `rules` and allows the call: the question shows
the line first ('"Always" allows it from now on, adding this rule: allow
shell@host git status *'). Once a question is closed its message and its
item leave these two lines out.
It is a command as a grant takes it (its first words with ` *` for one
that only reads, else the whole command; in the environment it was asked
in), an address's scheme and host with `/*` (`allow fetch
https://docs.example.com/*`), an MCP tool with ` *` (`allow mcp
github/list_issues *`), a file's folder with `/*` (`allow write_file
notes/*`, `allow read_file ~/Downloads/*`; a file at the workspace's top
by its name). The line goes at the end of `rules` in the section of the
definition that asked (`[agent:main]` for the agent in the chat, its
tasks and briefs; `[agent:helper]`, `[agent:researcher]`), after that
section's line when the file does not end in it, under a dated comment;
everything else in the file stays as it was. It is in force at once,
without `/reload`; take it out by editing `rules` and `/reload`. Always
is offered wherever Allow 24 h is and a line can name the call, never
for money, setup calls, a post where others read, the owner's mail, a
tool its server marks as needing a person each time, an MCP tool that
neither mcp.ini's `reads =` nor its server marks as a read (it may post
or send), a page read or a file outside the workspace once the run has read
outside text or text you did not type (that text chose the host or the
folder), a file whose name has a part
starting with "." (`.git/config`, `.npmrc`), a command asked because
files were written or to keep a sandbox command's changes, a household
member's or a room's call, or another agent's call through the proxy
(`[client:NAME]`). In the terminal its key is `a`.

`/stop` stops everything at once: the running turn (a model call under
way too: its request is closed), any shell command and everything it
started, background runs, what an app does, a live session, and harness's
own calls (a trigger's poll, a look for mail). (On Windows, which has no
process groups, each shell command, MCP server and browser runs in a job
object of its own, so what it started ends with it, harness's own end
included.) On Linux and macOS a run's command goes on when harness itself
is killed (a crash, SIGKILL). The next harness ends none by itself: the
chat says "Its command `sleep 25` is still going; /stop ends it.",
`/status` counts it, and `/stop` ends it with its whole process group. It
knows the command by its process number, when that process started and the
boot, as it noted them while the command ran (`state/commands/`). Where it
can't be sure, it says that the command may still be going and ends
nothing. A command that this harness was itself started from (it ended
harness and started it again) is left too, since its end would be harness'
own: "This harness was started from it, so /stop leaves it." `/new` starts a fresh
conversation; memory stays. Ctrl-C or a kill (SIGINT, SIGTERM; on Windows
Ctrl-C or closing the console) and `harness stop` do what `/stop` does, wait
a few seconds at most for all of that to end, log it, and end
harness; another instance can start at once.

Shell commands get only `PATH`, `HOME`, `LANG` and `TERM` (on Windows also
the system's own variables such as `SystemRoot`, `TEMP` and `APPDATA`,
without which programs there cannot reach the network or find their
files; MCP servers get the same). Stored secrets are masked in all tool
output as `[secret:NAME]` before anything is cut from it, and before the
model or the log sees it. A tool call gets at most what is left of the
turn's time.

Money tools ([Money](mcp-and-connectors.md#money)), `agent_save` (Agent definitions), the `trigger`
tool's `add` (Triggers), the `goal` tool's `add` ([Goals](self-change.md#goals)), the `workflow` tool's `save` (Workflows) and
`tool_save` (a tool the agent wrote) are
the exception: asked every time, with no Allow 24 h and no Always.
One thing lifts that, and only if you wrote it: a `standing.ini` whose
`[triggers]` section covers a `trigger add`, whose `[goals]` section
covers a `goal add`, or whose `[tools]` section covers a `tool_save`
(its check passed already), lets it run without a question, in a run of
`main` that has read only your own words
([Standing permissions](self-change.md#standing-permissions)). A `deny`
line still refuses it, and `agent_save`, `app_save`, `env_save`, a
workflow's save and money are never covered. The same file's `[skills]`
lets a `skill_save` run where only its default would ask.
