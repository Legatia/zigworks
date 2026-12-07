# Your editor: `harness acp`

`harness acp` makes harness an agent of your code editor: Zed, or any
editor that speaks the Agent Client Protocol (ACP). The editor starts it
and talks to it on its standard input and output, the way harness talks
to its own workers (see [Helpers](helpers.md)). It is one way more to
talk to harness, like Telegram, the desk and `harness chat`, with the same
gate.

In Zed's settings (`settings.json`):

```json
{
  "agent_servers": {
    "Harness": {
      "command": "harness",
      "args": ["acp"],
      "env": {}
    }
  }
}
```

Add `"--home", "DIR"` before `"acp"` for a data folder other than the
usual one. Then open the agent panel and start a thread with Harness.

**A session is a conversation.** Each thread the editor opens is a
conversation of its own, named `acp-` and 16 hex digits, and yours: what
you type there is your message, as in your own Telegram chat, and the
definition that answers is the one a new conversation gets (`main`). Its
context is dropped when the editor closes the session or quits; the
editor can't open an old one again. Commands (`/new`, `/stop`) are not
read there: use the editor's own buttons.

**What it shows.** Each tool call of the turn comes as a tool call in the
editor: pending, then completed or failed. What harness posts in that
conversation (the answer, "Changed 1 file in the workspace.", an error)
comes as the agent's text. A question of another kind than a tool call's
(a draft, a choice) is shown as text, to answer in Telegram or on the desk
with `/inbox`.

**Files you attach.** Your words are yours; a file the editor sends with
them (an embedded resource) is outside text, as a forwarded message is:
the turn starts marked with it (`editor file:///…`), so what asks after
outside text asks (see [Prompt injection](security-and-injection.md)).
Pictures and sounds are not taken. The files harness reads and writes are
its own workspace's, whatever folder the editor has open.

**Questions.** Whatever the gate would ask you in Telegram it asks the
editor, and only the editor: the call as Telegram shows it, with Allow
once, Always where Telegram offers it (it adds the same line to `rules`)
and Deny. Allow 24 h is not offered. Any other answer, or none in
`approval_seconds`, is Deny. It is the same inbox item, logged with
`"via":"acp"`, so the desk can answer it too.

**Stopping.** The editor's stop button stops the session's turn as `/stop`
does: commands end at once; a model call under way ends on its own, its
answer dropped and nothing it asked for run; the editor is told within
3 s. `/stop` in Telegram stops these turns too.

**MCP servers.** The servers the editor offers with a session are not
used: harness has its own (`mcp.ini`).

**Beside `harness run`.** While `harness run` holds the data folder,
`harness acp` passes everything on to it: the running harness listens on
127.0.0.1 (a free port each start), `harness acp` writes
`state/acp-request`, harness answers with the port and a one-time code in
`state/acp-code` (only you can read it; good for 60 s and once), and the
connection that gives the code is served. As with the desk, a program
running as you could read the code in that time. Without `harness run`,
`harness acp` opens the folder itself, as `harness chat` does, until the
editor closes it: no schedules run then, and `harness run` can't start
meanwhile. So start `harness run` first.

The log has `acp session opened` and `acp session ended` for each session;
its turns are chat turns in its conversation.
