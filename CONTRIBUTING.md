# Contributing

Thank you for looking. This repository holds Gweyn Harness (`harness/`)
and the tools around it. Each folder is a project of its own, with its own
README, tests and `LICENSE` (MIT).

## Reporting a bug

Open an issue. Say which project, its version, your system, what you did,
what happened and what you expected.

For harness, `harness report` writes one file for a bug report: the
version, your settings files, the log's last 200 lines and `harness
doctor`'s lines, with every stored secret masked. The log holds what was
said in conversations that are not private, so read the file before you
attach it and take out what you would rather not share.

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
