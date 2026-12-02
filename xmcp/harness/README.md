# xmcp with harness

What makes xmcp a job harness does for you: the server in `mcp.ini`, the
token in harness's key store, a reading of the new mentions every working
morning with replies drafted, and the rules that let that run without a
question while everything else is still asked.

```
harness/
  mcp.ini          the server: xmcp with your x file, the token from the key store
  rules            what may run unasked: the morning reading's reads and drafts
  triggers.ini     the morning reading
```

## Setting it up

1. **The x file.** Copy `examples/x.ini` into a folder of yours and set
   `account` and `daily_posts` as the xmcp README says.
2. **The token**, into harness's key store, never into a file:
   `harness secret add x-bearer` (it asks for the app's bearer token and
   doesn't show it).
3. **The server.** Add `mcp.ini`'s section to the `mcp.ini` in your data
   folder, with the paths to `xmcp` and your x file. The section's name
   must stay `x`: the rules call the tools by it.
4. **The rules.** Add `rules` here to yours. Without them everything still
   works, and each read is a question.
5. **The morning reading.** Add `triggers.ini` here to yours.
6. `/reload` in the chat (or start harness). `harness trigger run
   x-mentions` runs the reading once now.

## What may run unasked, and what may not

- **The morning reading** (`[schedule:x-mentions]`) may read the new
  mentions, the posts they answer and their authors' profiles, and keep
  drafted replies in xmcp's own file. Each read counts toward the x
  file's `daily_posts`, which stops a read before it is made.
- **Nothing posts.** xmcp has no tool that posts, likes, follows or sends
  a message, and its token can't. A draft reaches X only when you open
  its link and press Post yourself.
- **Marking a draft posted or dropped** is yours: the rules leave
  `x_draft_mark` out, so in a chat it is asked, and a run nobody watches
  never calls it.
- **Search and other accounts' posts** (`x_search`, `x_posts`) are left
  out of the rules: in a chat they are asked each time, since each is a
  paid read you may not expect.
