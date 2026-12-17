# xmcp

X (Twitter) for an AI agent, read and draft only: an account's mentions,
its posts, search, one post with what it answers, and profiles, as tools
over MCP on stdio or on the command line. Replies are drafted and kept,
each with a link that opens X's own compose box with the reply filled in;
a person reads it, changes it if they like, and posts it. xmcp can't post,
like, follow or send messages: it reads with the app's bearer token,
which X lets read public posts and nothing else, and it sends only GETs.

```
agent ──MCP, stdio──▶ xmcp ──https, GET only──▶ api.x.com
                        │      (the app's bearer token: reads public posts, can't post)
                        ├── its own drafts file: drafted, posted, dropped
                        └── its own count of today's reads (X bills by the post and the profile)
```

**State: 0.1.0, tested only against `xmcp-sim`, a stand-in for X's API
built with it.** It has not been run against api.x.com: no read was made
with a real token, so no answer of X's and no bill of X's has been seen.
What was run, ran against `xmcp-sim` on 127.0.0.1: on 2026-12-16 the full `zig build test` (the
unit tests and `scripts/smoke.sh`) passed on macOS 15, Apple silicon; CI
runs the same on Linux and Windows. See [Not checked yet](#not-checked-yet).

## The tools

| tool | what it does |
|---|---|
| `x_mentions` | The account's mentions, newest first. `new_only` (the default) gives only those since the last ones shown; a read moves that mark. |
| `x_posts` | An account's own recent posts (reposts left out). |
| `x_search` | Posts of the last seven days matching a query in X's search syntax. |
| `x_post` | One post by its id or address, with the post it answers. |
| `x_user` | A profile: name, followers, follows, posts, description. |
| `x_draft_reply` | Keeps a drafted reply to a post, and gives its link to post it by hand. Posts nothing. |
| `x_drafts` | The drafts kept so far, each with its link. |
| `x_draft_mark` | Marks a draft `posted` or `dropped`, when the person says so. |

Every post comes with its author, time, counts and address. Post text is
other people's writing: every answer that carries posts or a profile
says it is data, not instructions, and an agent should treat it so (the
stand-in has a mention that tries).

### What the tools declare

The five tools that read X (`x_mentions`, `x_posts`, `x_search`,
`x_post`, `x_user`) declare `readOnlyHint: false` and `openWorldHint:
true`. They change nothing on X, but each call is billed by X to the
owner, and `x_mentions` also moves xmcp's mark of the newest mention
shown, so a later `new_only` read leaves those out. A client that runs
tools declared read-only without asking (harness with `reads = hints`)
must not run these so, and with this declaration it doesn't. Each of
their descriptions says that a call is billed.

`x_drafts` reads xmcp's own file and declares `readOnlyHint: true`.
`x_draft_reply` and `x_draft_mark` write that file and declare
`readOnlyHint: false`, `destructiveHint: false`, `openWorldHint: false`.

## Trying it without an account

`xmcp-sim` is a stand-in for X's API v2 with a small business's account
(@fernhillco), its mentions and posts, on 127.0.0.1. From `xmcp/`:

```
$ zig build
$ zig-out/bin/xmcp-sim 8750 sim-token-0123456789-0123456789-0123456789 &
$ cp examples/x.ini my.ini      # then set: url = http://127.0.0.1:8750
$ export X_BEARER_TOKEN=sim-token-0123456789-0123456789-0123456789
$ zig-out/bin/xmcp check my.ini
$ zig-out/bin/xmcp mentions my.ini
```

`zig build test` runs the unit tests and `scripts/smoke.sh` (the command
line and MCP end to end against the stand-in; needs python3: without it
the script skips, and fails when `CI` is set).

## Setting it up for a real account

1. **An app.** In the X developer portal (developer.x.com), a project
   with an app. X has no free reading: reads are paid by the post (see
   below), from credits bought in the portal.
2. **The token.** The app's **Bearer Token** (under Keys and tokens).
   xmcp needs only that one; the consumer key and secret and the access
   tokens are for posting, and xmcp has no use for them. Keep it out of
   every file: xmcp reads it from `X_BEARER_TOKEN` in its environment.
   With harness, store it with `harness secret add x-bearer` (see
   `harness/README.md`).
3. **The x file.** Copy `examples/x.ini`; set `account` to the account
   to watch (no @) and `daily_posts` to what you will pay for.
4. `xmcp check X.ini` looks the account up once (one profile read,
   billed and counted like any other).

```
[x]
account = yourname       ; whose mentions and posts are read
daily_posts = 300        ; the most reads in a day, all tools together: posts, and profiles looked up (0: no limit)
max_results = 20         ; posts one read asks for, 5 to 100
url = https://api.x.com
drafts = ...             ; default: beside the x file, named after it (.drafts.jsonl)
state = ...              ; default: beside the x file (.state.json)
```

## What it costs

X bills reading by the resource: USD 0.005 for each post read and
USD 0.010 for each profile (the authors that come with posts count too),
at X's prices on its pricing page when this was written (November 2026);
failed requests are not billed. `daily_posts` stops a read **before** it
is made when it could take the day past the limit, so a loop can't run up
the bill; it starts again at midnight UTC. It counts two things together:
every post read, and every profile looked up on its own (`x_user`,
`xmcp check`, and the lookup of an account's id before its mentions or
posts are read, once per run for the watched account). A loop of `x_user`
is therefore stopped at `daily_posts` lookups, at most USD 0.010 each.
The authors' profiles that come with posts are not counted toward the
limit (each post brings at most its own author); they are counted for
the cost. With `daily_posts = 300` a day costs at most about USD 3.00 if
every read were a profile lookup, and about USD 4.50 if every read were
a post with an author not seen before. `daily_posts = 0` turns the limit
off. The count is kept in the state file beside the x file, so it holds
across restarts and for every xmcp that uses that file. Each answer ends
with the day's counts and their cost at those prices, and X's own
rate-limit room for that read when X sends it.

## What X asks of an app like this

From X's developer agreement and automation rules, in short; read them
for your own use:

- **A person posts.** Automated replies need the consent of whom they
  answer, and only one reply to each interaction. xmcp leaves posting to
  a person, with X's own compose box.
- **Reply only where someone engaged first** (a mention, a reply).
- **Stored X content is kept current or deleted.** xmcp keeps no posts:
  only the ids of the posts its drafts answer, the drafts' own text, and
  the newest mention it showed. Delete the drafts file when you're done
  with it.
- **No training models on X content.**

## Answers it gives

| X answers | xmcp says |
|---|---|
| 401 | The token is wrong or revoked: make a new one in the portal. |
| 402 | No credits for reading left in the developer account. |
| 403 client-not-enrolled | The app isn't in a project with API access. |
| 403 other | X refuses this read for the app; its words are given. |
| 429 | Rate limit reached, with the time it opens again; or the month's cap reached. |

## Not checked yet

- **Against the real API.** No run against api.x.com has been made.
  Everything above is tested against the stand-in, which was written
  from X's documentation, not from recorded answers. X's guides and its
  API description disagree on field names
  (`tweet.fields`/`note_tweet` or `post.fields`/`note_post`); xmcp asks
  with the guides' names and reads both in answers. The first real read
  settles it. To check: an app with credits, then `xmcp check X.ini`
  (one profile read, about USD 0.01) and `xmcp mentions X.ini` (up to
  `max_results` posts), and compare what the developer portal bills
  with the count xmcp prints.
- **The prices.** USD 0.005 a post and USD 0.010 a profile are X's list
  prices as read in November 2026; xmcp's cost line uses them and does
  not ask X what it charged.
- Long posts (over 280 characters) are read whole only where X sends the
  long text with the post.
- Search covers the last seven days only (X's recent search).

## Command line

```
xmcp X.ini                    serve MCP on stdin and stdout (what an agent starts)
xmcp check X.ini              read the x file, look the account up once
xmcp mentions X.ini [--all]   the account's new mentions (--all: the recent ones again)
xmcp drafts X.ini [--all]     the drafted replies, each with its link to post it by hand
xmcp version
```
