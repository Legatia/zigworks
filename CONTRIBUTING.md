# Contributing

Thank you for looking. This repository holds Gweyn Harness (`harness/`)
and the tools around it. Each folder is a project of its own, with its own
README, tests and `LICENSE` (MIT).

## Reporting a bug

Open an issue. Say which project, its version, your system, what you did,
what happened and what you expected.

For harness, `harness report` writes one file for a bug report,
`harness-report-DATE-TIME.txt` in the folder you run it from. It runs
`harness doctor`, so it makes one short request to the model.

**What the file holds:**

- the time, the version, your system and processor type, and the path
  of the data folder (your user name is in that path);
- `harness doctor`'s lines: the model and provider, the bot's name and
  whether you are paired, your home's name and Home Assistant's address
  where one is connected, the triggers' names, and the paths of programs
  it found;
- each settings file that exists, whole: `config.ini`, `rules`,
  `mcp.ini`, `triggers.ini`, `folders.ini`, `environments.ini`,
  `logins.ini`, `standing.ini`, `goals.ini`, the home butler's
  `home.ini` and `car.ini`, and older `tasks.ini` and `briefs.ini`.
  What you wrote in them is in the report: phone numbers, handles and
  mail addresses (`owner`, `members`), the names in `[butler] escalate`
  and `[model] hide`, addresses of your own servers, paths on your
  computer, the feeds, pages and searches you follow with your tasks'
  instructions, your goals, the devices and rooms of your home, and each
  login's name, site and user name (`logins.ini`; never its password);
- every file in `workflows/`, whole: the butler's routines, and a
  medicine's name and times where you set a reminder;
- `state/status`: the process id, the last tick's time, and the hash of
  the log's last line;
- the log's last 200 lines. They hold your recent messages and the
  replies, the commands you typed with their text (`/remember …` too),
  each tool call with up to 2 KB of its input and of its result (so the
  start of a page or a file it read), and each decision of the gate.

**What it leaves out:**

- the value of every stored secret your settings name (on Linux, every
  stored one), replaced by `[secret:NAME]` wherever it appears, and
  anything that looks like a Telegram bot token or a password in an
  address. A token you typed into a settings file yourself (a `header =`
  or `env =` line) is not a stored secret and stays as typed;
- the words of a private conversation: the log has only their sizes and
  hashes;
- the files in `memory/` and `workspace/`, the saved conversations
  (`state/contexts/`), `persona.md`, `principles.md`, the people file,
  skills, definitions, and `mail.ini`.

Issues are public: read the file before you attach it and take out what
you would rather not share.

A flaw in the gate, a sandbox, the log or the handling of secrets is not
for a public issue: see [SECURITY.md](SECURITY.md).

## Building and testing

Zig 0.17.1, and nothing else for most projects.

```sh
cd harness
zig build                                # zig-out/bin/harness
zig build test -Dbrowser-tests=false     # the unit tests and the end-to-end script
zig build unit -Dtest-filter=WORD        # only the unit tests whose name has WORD
```

Harness's full run takes ten minutes or more. Its browser tests need
Chrome, which is why the line above leaves them out; CI runs them. On
Linux the sandbox tests need bubblewrap and unprivileged user namespaces.
The other projects are `zig build test` in their folder.

CI runs every project's tests on Linux, and most on macOS and Windows
(`.github/workflows/ci.yml` says which).

## Changes

- For anything larger than a fix, open an issue first and say what you
  have in mind. It saves you work if it doesn't fit.
- One change per pull request, with tests that fail without it.
- No new dependencies: the projects use the Zig standard library (and the
  system's own libraries where a README says so).
- Format only the lines you touch. Some files keep Windows line ends;
  `.gitattributes` says which must not.
- Say in the docs what the change does, in the page that covers it
  (`harness/docs/`), and say plainly what was tested against the real
  service and what only against a stand-in.
- A commit message says what is true after the change, in a sentence.

By sending a change you agree that it is under the project's MIT licence.
