# Cases and company agents

## Cases

A case is a matter with an institution that runs for weeks or months:
inherited shares at a transfer agent, an insurance claim, a pension
transfer, a council permit, a bank dispute. An errand (the errands
skill, [Errands](errands.md#the-errands-skill)) finds, contacts and books
within 30 days; a case keeps a checklist, who owes
the next step, references, documents, letters, a fee and its cap, for as
long as it takes.

```
You:     /case new Dad's shares at TransferCo; by 2027-01-31; fee max 100 usd; helper clerk
Butler:  Case 1 started: Dad's shares at TransferCo. Deadline 2027-01-31. Fee at most 100 USD. /case 1 shows it; …
You:     /case 1 party TransferCo; mail @transferco.example
You:     /case 1 ref holder number = C0012345678; party TransferCo
You:     /case 1 task sign the stock power form; due 2026-12-12
Butler:  Case 1, step 1: sign the stock power form (you, due 2026-12-12). Next: yours: sign the stock power form (step 1, due 2026-12-12).
09:00    Case 1 (Dad's shares at TransferCo): yours: sign the stock power form, due 2026-12-12 (in 3 days). /case 1 done 1 when it's done.
You:     /case 1 done 1
Butler:  Case 1: step 1 done. Next: Alfie's: no step left (close it, or add one).
```

You can also say it in the chat; the agent then works the case with its
`case` tool.

- **What it is.** A record in `state/cases/N`, written whole before
  anything acts on a change, so a restart loses nothing: the title, the
  deadline, the helper, parties (name, mail addresses or `@domain`s,
  phone), references, steps, documents, letters, the fee, the share list,
  the company agents, notes, the wait, and the record: one event per
  change with when, who, and the inbox item and log line behind it. The
  agent does the work in turns of the case's conversation; the case does
  nothing between turns.
- **Who owes the next step** is the first step not done: yours, the
  institution's or the agent's (by the name it has: Alfie unless you
  gave it another). It is on the page, in `/cases` and on the
  Errands topic's card: your open steps under Pending, the other open
  cases under Next. `/overview`, the summaries and the desk call them
  "your task", not "waiting on you": that is an open question's word.
- **Your tasks.** A step marked `you` (`/case N task TEXT; due DAY`, or
  the agent's `task`) is something only you can do: sign, get the
  medallion stamp at the bank, post the originals, show ID. You are
  reminded in the Errands topic 3 days before, the day before and on the
  day (from 09:00), then once a week while it is overdue. Only you mark it
  done (`/case N done K`); the agent's `done` refuses your steps. Your
  done is written on the record and starts a turn in the case's
  conversation, so the agent takes the next step.
- **Replies.** With your mailbox on ([Mail](mail.md)), harness reads the last 14
  days of mail every 30 minutes while an open case names a party with
  mail. A mail matches a case when its sender is one of the case's
  parties (the address, or a party's `@domain` and its subdomains) and
  one of that party's reference values is in its subject or text, or the
  party has no reference yet. It is filed as a letter in (sender,
  subject, the mailbox's id; never the text), the case's wait ends and a
  turn starts there; you get a line. A mail two cases could take is filed
  on neither, and you are told to add a reference. harness matches,
  never a model.
- **A scanned letter** is a document: the agent's `match` (sender,
  reference, the scan's path) files it on the case they match, with the
  scan's SHA-256. Reading what the scan says is not built here (the
  documents work).
- **Long waits.** A wait lasts up to 365 days (`/case N wait 2027-03-01;
  for TransferCo's answer`, or the agent's `wait`); its end, or a matched
  reply, starts one turn. The deadline is said 7 days and 1 day before. A
  case with nothing new for 60 days is said once. A case never gives up by
  itself: you close it (`/case N close OUTCOME`) or cancel it.
- **Documents** are workspace files linked by path with their SHA-256
  and size (`/case N doc cases/1/form.pdf; note the transfer form`). The
  page says when one changed or went missing since it was linked.
  `cases/N/` in the workspace is a good place for them; [folders.ini](folders-and-environments.md#folders) can
  give that folder roles (`[cases/1] read = owner, agent:main,
  agent:clerk`).
- **Post.** You post it; harness follows it. `/case N posted DPD
  1000123456789U; to TransferCo; what the signed forms` writes a letter
  out and tracks the number with [Deliveries](errands.md#deliveries). The page shows its status,
  and its delivery is written on the case and said once.
- **The fee.** `fee max 100 usd` is the most the case's fees may come to;
  without a cap no fee is paid for it. The case adds no way to pay: a
  payment is a money tool's call, asked every time
  ([Money](mcp-and-connectors.md#money)).
  The agent declares one first with `fee` (the whole call: `tool`,
  `input`, `for`); harness reads its amount as the money checks do
  (mcp.ini's `amount =`) and refuses it when paid plus declared plus this
  is over the cap. When the agent then makes that exact call, the gate
  checks the cap again (over it: refused, nobody asked), asks you as for
  every payment, and writes the payment on the case with your answer's
  item and the gate's log line. Your own payment is a note (`/case N paid
  50 usd; for the waiver fee`), counted against the cap and refused over
  it. A money call that was not declared is not on any case.
- **Notes for one case.** `note` (yours or the agent's) is kept on the
  case, in `state/`, not in memory and not in the workspace. Only your
  own conversations' turns and the case's helper read it; schedules,
  triggers, workflows, members and other helpers have no `case` tool. The
  agent's `note` after outside text is asked, as `remember` is.
- **The helper.** A case may name a definition (`helper clerk`). Alfie
  delegates to it with the task's `case` (`delegate` `{"tasks":
  [{"task": …, "agent": "clerk", "case": 1}]}`), in the same turn (not
  `later`). That helper's `case` tool is its own case's only: `show`,
  `note`, `step`, `done` (not yours), `doc`, `letter`. Its hard limits
  stay ([Helpers](helpers.md)): contacts, payments and questions to you are Alfie's.
- **Only in your conversation.** The `case` tool exists in turns of your
  own conversations, not in a private one. Gate kind `case`, allowed by
  default (`deny case *` turns it off); `start` and `note` are asked once
  the turn read outside text; `share` always asks you.
- **The record of the whole case.** `harness case N record --out
  case-1.json` writes it signed with the receipts' key ([Receipts](security-and-injection.md#receipts-harness-receipt)): the
  case's file as it is, each document re-hashed now (`same`, `changed`,
  `missing`), and a receipt for each event that names a log line (a
  company agent's call, a paid fee). `harness case verify case-1.json
  [--key HEX]` checks the signature, the case and each receipt. It proves
  what a receipt proves and no more.

| Command | What it does |
|---|---|
| `/cases` | open cases, then ended ones |
| `/case new TITLE; by DAY; fee max AMOUNT CUR; helper NAME` | starts one; every part after TITLE is optional |
| `/case N` | its page |
| `/case N task TEXT; due DAY` | a step only you can do |
| `/case N step TEXT; who you\|institution\|agent; due DAY; party NAME` | a step |
| `/case N done K` | marks step K done |
| `/case N party NAME; mail ADDRESS, @domain; phone P` | who it is with; replies from them are matched |
| `/case N ref LABEL = VALUE; party NAME` | a reference number |
| `/case N doc PATH; note TEXT` | links a workspace document with its SHA-256 |
| `/case N letter in\|out PARTY; what TEXT; ref R; doc K` | a letter |
| `/case N posted CARRIER NUMBER; to PARTY; what TEXT` | a letter you posted, tracked |
| `/case N fee max AMOUNT CUR`, `/case N fee none` | the fee's cap |
| `/case N paid AMOUNT CUR; for WHAT` | a payment you made, counted against the cap |
| `/case N share LABEL = VALUE`, `/case N share rm K` | what its company agents may be sent |
| `/case N guest SERVER [key HEX]`, `/case N guest rm SERVER` | attaches a company agent (below) |
| `/case N note TEXT` | a note for this case only |
| `/case N wait DAY; for WHAT`, `/case N wait none` | waits (up to 365 days) |
| `/case N by DAY\|none`, `/case N helper NAME\|none` | the deadline, the helper |
| `/case N close OUTCOME`, `/case N cancel`, `/case N rm` | ends it; removes an ended one |

Not built: reordering steps; reading a scan's sender and reference from
the image; cases on the desk's pages. Not run: anything against a real
mail server, carrier or company agent; the tests use stand-ins.

## Company agents

A company's own agent (a transfer agency's, a bank's, an insurer's)
reached over MCP at the company's address: not ours, and not a program
of yours. It runs on the company's servers, so harness fences what goes
to it and what is done with its answers. It is attached to one case.

```ini
[transferco]
url = https://agent.transferco.example/mcp
login = oauth
guest_of = 1
company = TransferCo
reads = status, documents_needed
```

- **mcp.ini.** `guest_of = N` (a case's number) and `company = NAME`
  go together, on a server at a `url` ([Servers at a url](mcp-and-connectors.md#servers-at-a-url)); with `command`
  they are refused. Its token or sign-in is as for any server.
- **Attaching is yours, and pins it.** `/case 1 guest transferco` writes
  on the case the company's name and its address as mcp.ini has them now,
  and its result key (below). The reply shows the share list in full.
  Until then every call is refused. A call is also refused when the case
  has ended, the agent was removed (`/case 1 guest rm transferco`), or
  mcp.ini's `url` or `guest_of` no longer match what you attached: attach
  it again.
- **Tied to its case.** Its tools are in no run's list but a helper's
  delegated with `case: 1` whose definition lists them (`tools: read_file,
  case, transferco/*`). Never Alfie's own, never a schedule's.
- **The share list.** Only values on the case's share list may be sent:
  `/case 1 share holder number = C0012345678` adds one, and the agent's
  `share` asks you every time, showing the company, its address and the
  whole list after the change. Every string and number of a call's input
  passes only when it is a listed value, or free text (at most 500 bytes)
  holding no run of 3 or more digits, no `@`, and none of the case's own
  facts that the list lacks (a reference, another party's name, mail or
  phone, a document's path, a note). Anything else refuses the call,
  saying which field and why.
- **Asked every time.** Each question names the company, its address, the
  case and the values the call sends. A tool listed under `reads =` goes
  to the gate as a read; every other tool of a company agent is asked
  every time, with no "Allow 24 h", whatever rules or grants say (a deny
  rule still refuses). A run nobody watches never reaches it.
- **After its answer.** Its answer is outside text (`mcp transferco`, as
  other servers'). While a run has read it, every write the gate would
  allow (a file, a command, an MCP call that isn't a read, money,
  `remember`, `case` changes; not a post to you) is asked every time instead, and the
  question says why; unattended it is refused. The mark passes from the
  helper to Alfie with its answer.
- **Code it ships.** harness never runs a company's file by itself. In a
  run that read a company agent's answer a command on the host is
  refused: it runs in a sandbox environment ([Environments](folders-and-environments.md#environments); give the
  helper's definition `environment = NAME` with `network = off`).
  Limiting such a sandbox's network to the company's own host is not built
  here (per-host network for environments is another piece of work).
- **The record both sides can check.** Every call is an event on the
  case: the tool, the values sent, the answer's size and SHA-256, the log
  line, and its signature's state. A company that signs its answers
  publishes its key at its own origin,
  `https://ORIGIN/.well-known/si.gweyn-result-key.json`:
  `{"alg":"ed25519","key":"64 hex"}`. harness reads it once when you
  attach the agent (or takes `key HEX` from you) and pins it on the case.
  A result carries `_meta["si.gweyn/signature"]`:
  `{"alg":"ed25519","sig":"128 hex"}` over these bytes, HASH being the
  SHA-256 of the result's text items joined by a line feed:

  ```
  mcp-result 1
  tool TOOL
  sha256 HASH
  ```

  The agent sees "signed; verified", "did NOT verify" or "not signed"
  in front of the answer; nothing is said when the company publishes no
  key. The signature does not bind the question asked (a signed answer
  could be replayed for the same tool), and no company implements this
  today.

Not run: a real company agent. The tests use a stand-in server inside
harness with a test key.
