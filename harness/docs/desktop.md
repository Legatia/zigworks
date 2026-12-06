# Desktop use

harness uses desktops through [deskmcp](../../deskmcp/), an MCP server of its
own: a headless Linux desktop (headdesk) on Linux or in a Lima VM on a Mac,
or the Mac's own screen (headsight). deskmcp's file
(`~/.config/deskmcp/desks.ini`) lists the desktops and what may be done on
each; looking only is the default.

```
$ harness connect deskmcp       # [deskmcp] in mcp.ini: command = deskmcp, reads = hints
```

- Its looks, finds and waits are reads: they run unasked when you are
  there.
- Its clicks, keys and typing are marked by deskmcp
  (`_meta["anthropic/requiresUserInteraction"]`), as kvmmcp's acting tools
  are: asked every time, no "Allow 24 h", never for a helper or in a run
  nobody watches. `harness audit` lists both servers as acting on a
  screen.
- Each acting call names the frame it was decided on and says its intent;
  the question shows both. A target whose name holds one of deskmcp's
  irreversible words (pay, send, delete...) is refused until the call says
  `irreversible: true`, so the question says that too.
- The result's first line names the pictures before and after (hash and
  SHA-256); harness's log keeps it, so `harness receipt N` covers what was
  on screen. The pictures are in deskmcp's data folder.
