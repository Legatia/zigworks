# Security

This repository holds Gweyn Harness (`harness/`), a personal agent that
runs on your own computer, and the tools around it. Harness acts for its
owner: it runs commands, reads pages and mail, and calls services. A flaw
in what holds it back is a flaw in the product, and we want to hear of
it.

## Reporting

Please report in private, not in a public issue.

1. On GitHub, open this repository's **Security** tab and choose
   **Report a vulnerability**. Only the maintainers see the report.
2. If that button is not there, open an issue that says only that you
   have a security report and how to reach you. Put no details in it.

Say what you did, what happened and what you expected: the version
(`harness version`), the system, the settings that matter (rules, grants,
`standing.ini`, the MCP servers), and the steps. The lines of the log for
the call help most: `harness receipt` prints them for one tool call, with
a signature.

We read every report and aim to answer within seven days. This is a small
project with no bounty. We will say in the release notes what was fixed
and, if you wish, who found it.

## What counts

For harness, anything that lets someone other than the owner make it act,
or lets it act without the question its rules call for:

- A tool call that runs when the gate should have asked or refused: text
  from a page, a file, mail or an MCP server that gets an action through
  ([Prompt injection](harness/docs/security-and-injection.md) says what is
  held and how).
- A way out of a sandbox, or a write outside the folders a call was given.
- A secret (a key, a token) that reaches a model, a log, a file or
  another host it was not meant for.
- A log entry that can be changed or removed without `harness log verify`
  noticing, or a receipt that verifies for a call that did not happen.
- A message from someone who is not the owner or a member that is taken
  as theirs (Telegram, WhatsApp, the desk, the editor connection, the
  proxy for other agents).
- The desk's local server answering another user of the computer, another
  site in the browser, or the network.

For the other tools here (trigrep, headterm, keygate, the MCP servers):
anything that breaks what their README says they hold, such as keygate
handing out a key, or an MCP server doing what its file does not allow.

Not a flaw in this sense: what the owner allowed with a rule, a grant or
a standing permission; what a model says; and a service's own behaviour.
[Limits](harness/docs/limits.md) lists what harness does not try to do.

## Versions

Fixes go into the newest release of each tool. Older releases are not
patched. For harness, [the changelog](harness/CHANGELOG.md) says what each
release changed.

## What has and has not been checked

Harness is early software. Its gate is tested by its own tests and by
`harness audit`, which puts the calls a hostile page would ask for to the
gate as your rules set it. No outside party has reviewed it.
[Overview](harness/docs/overview.md) says what has met the real services
and what has only met stand-ins.
