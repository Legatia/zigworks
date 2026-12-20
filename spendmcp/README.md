# spendmcp

spendmcp keeps an agent's purchase requests and their record, checks them
against the owner's soft rules (a payees list, budgets per payment and per
month), and opens keygate's checkout window for them, as tools over MCP on
stdio or on the command line.

```
agent ──MCP, stdio──▶ spendmcp ──stdin/stdout──▶ keygate checkout   holds the card; opens the
                         │                                          window, fills the card
                         ├── spend.ini: card, payees, budgets (the owner's file)
                         ├── record.jsonl: one JSON line per request, checkout and outcome
                         └── handover/ID.json: a shop's cookies for one checkout, deleted once used
```

spendmcp holds no card and can't read one. keygate (`../keygate`) keeps
the card and its hard limits (`[card:NAME]` in keygate's rules: payees,
`max_per_payment`, `per_month`, `expires`), fills it on the shop's
checkout page, and the owner reads the total and presses the shop's Pay
button. Nothing is paid without the owner. See keygate's README,
[Checkout](../keygate/README.md#checkout).

**State: 0.1.0. Run against a stand-in keygate only.** What has run: the
unit tests and `scripts/smoke.sh` on macOS (Apple silicon) on 2026-12-18,
both with `spendmcp-standin-keygate` in keygate's place (it opens no
window and holds no card). spendmcp has never started a real keygate
checkout. Windows and Linux builds compile; neither has run there yet.

## Tools

| Tool | Fields | Answer |
|---|---|---|
| `spend_request` | `payee`, `domain`, `amount` (a string: `"42"`, `"42.50"`), `currency`, `reason`; `items` (strings), `reference` | `{"id":"r1a2b3c4d","outside":[...]}`: the rules the request is outside, of `not on your payees list`, `over your budget per payment`, `over your monthly budget`. Being outside one doesn't block the request. |
| `spend_checkout` | `id`, `url` (the shop's checkout page, https) | `{"id","status":"opened","cookies":N,"outside":[...]}` at once, or an error saying why not. keygate's own refusal comes later, as the status `refused`. |
| `spend_status` | `id` | `{"id","status","payee","domain","amount","currency","outside"}`, with `card` after a checkout and `why` when refused or unknown. |

`outside` is worked out again whenever it is shown while a window can
still be opened for the request (waiting, closed, refused): from the
rules as they are now and what this month's other checkouts opened,
with the request's own amount once. A request within the budget when it
was made can be over it by its checkout, when another was paid between.
The checkout line records the list as it was when the window opened, and
that is what a paid, open or unknown request shows. `spendmcp status ID
--json`, which harness reads for its question, gives the same.
| `spend_list` | `since` (YYYY-MM-DD, UTC) | `{"requests":[{"id","status","payee","domain","amount","currency","at"}]}`, oldest first, the latest 200. |

Statuses: `waiting` (no checkout yet), `open` (its window is open),
`paid` (keygate filled the card and then the page left the checkout:
the owner pressed Pay; not a receipt), `closed` (the window closed
otherwise), `refused` (keygate said no, or couldn't be run, with
`why`), `unknown (see keygate's log)` (no clear answer: keygate's answer
was missing or not its kind, it was ended by a signal, it gave none in 2
hours and spendmcp ended it, or spendmcp stopped before it answered). An
unknown checkout counts toward the monthly budget, and the request can't
be checked out again. Ending keygate after 2 hours: on Linux and macOS
it is told to end (SIGTERM), closes its window, removing the window's
profile, and ends by the signal; one that hasn't ended 10 seconds later
is killed. On Windows it is ended at once, and its browser with it. A
keygate ended by a signal from anything else (kill, a logout) is unknown
too, whatever it answered.

A request is refused when its amount is not a positive decimal with at
most the currency's decimals (`0`, `-5`, `1e3`, `12.345` EUR, `5,00`, `
5`), when its currency is not one of EUR, USD, GBP, PLN, CHF, CZK, SEK,
NOK, DKK, HUF, RON, BGN, JPY, CAD, AUD (two decimals each, JPY none: the
same table and checks as keygate), or when its domain is not a domain.
The amount is recorded in the currency's decimals (`42.5` → `42.50`).

`spend_checkout` refuses a request that is `open`, `paid` or `unknown`,
and a second window while one of its own is open (keygate refuses a
second window from anyone). A `closed` or `refused` request may be
checked out again. keygate's answer comes only when its window has closed
(up to about 30 minutes, longer with a bank's check), so a thread waits
for it and records the outcome.

## The rules file

`spend.ini` in the state folder, or `--rules FILE`, or `SPENDMCP_RULES`.
`examples/spend.ini` has each setting with a comment. It is read again
for every request and checkout.

| Setting | Default | What |
|---|---|---|
| `card` | required | keygate's card (`keygate card add NAME`) |
| `keygate` | `keygate` (on PATH) | keygate's program |
| `payees` | none | shops' domains; a subdomain of one is on the list |
| `budget_per_payment` | none | per currency: `50 EUR, 60 USD` |
| `budget_per_month` | none | per currency; counts the checkouts opened in the calendar month (UTC) whatever came of them, except those keygate refused |

A request in a currency a budget doesn't name counts as over it: there is
no exchange rate.

## The state folder

`--state DIR`, else `SPENDMCP_STATE`, else the folder spendmcp runs in
(harness starts each MCP server in a folder of its own).

- `record.jsonl`: one JSON line per event, only ever added to, under a
  lock, readable by the owner only: `request` (payee, domain, amount,
  currency, reason, items, reference, the rules it is outside),
  `checkout` (the card's name, the url, spendmcp's process id, how many
  cookies were handed over), `outcome` (`paid`, `closed` or `refused`
  with `why`). A request's status is read from its last line. No event
  has a place for a cookie's value or a card's number.
- `handover/ID.json`: the shop's cookies for request ID, written by
  harness's web tool (`hand_over`): a JSON list of DevTools'
  `Network.Cookie` objects, or the object `Network.getAllCookies`
  answers (`{"cookies":[...]}`). A plain file of mode 0600: spendmcp
  refuses one that other users could read, and a link or a pipe in its
  place (it is not opened through a link). It is read when the checkout starts, passed to
  keygate on its standard input and deleted, whatever was in it; keygate
  sets only those on the request's domain. A file nobody will use is
  deleted when spendmcp starts serving and before each checkout (but the
  file of the request being checked out, which is read or refused as
  above): one an hour old, one for no request, and one for a request that is paid or
  unknown (also when its checkout is refused for that). spendmcp makes
  the folder (0700) when it starts serving. On Windows the file's and folder's
  permissions are not checked or set.

## Command line

```
spendmcp [--state DIR] [--rules FILE] serve     serve MCP on stdin and stdout
spendmcp [--state DIR] list [SINCE]             the requests and their status
spendmcp [--state DIR] status ID [--json]       one request; --json prints
                                                {"id","status","payee","domain","amount","currency","outside"}
spendmcp [--rules FILE] checkout-status         whether keygate's checkout window is open
spendmcp version
```

Exit codes: 0 done, 1 failed or not found, 2 usage. `status` from another
process says `open` while the spendmcp server that started the checkout
still serves. `checkout-status` runs the keygate the rules name
(`keygate checkout status`) and prints `open` (exit 0) or `none` (exit 1,
also when there is no keygate program to run); when keygate can't tell,
or the rules file can't be read, it exits 3 with why on standard error.
harness asks it before every call to a desktop-control tool.

## What the model sees

Statuses, the payee, the domain, the amount and currency, the rules a
request is outside, the card's name, and keygate's reason for a refusal.
Never a card's number, expiry or security code (spendmcp never has
them), and never a cookie's value: keygate's reason is cut to one line of
300 bytes, a run of 12 digits or more is left out of it, and a reason
that holds a handed-over cookie's value is replaced. The request with
the cookies is built in one buffer, wiped once keygate has answered.

## Limits

- The rules here are soft: a request outside them can still open a
  window. keygate's `[card:NAME]` limits are the hard ones, and the
  card's limit at the bank is the only one that holds if the computer
  itself is taken over.
- "paid" means the page left the checkout after the fill; whether the
  payment went through shows in a receipt, which spendmcp doesn't read.
- If spendmcp stops while a window is open (its input closed, or it was
  ended), it doesn't wait: keygate's window stays and its answer is
  lost, so the status is `unknown (see keygate's log)`. keygate's log has
  the outcome. keygate is started detached from spendmcp's process group
  (on Windows outside its job, where the job allows it: harness's does),
  so ending spendmcp with its group, as harness's `/reload` and quit do,
  leaves the window open.
- `open` from another process (`spendmcp status`) is judged by whether
  the spendmcp server that wrote the checkout still serves: a server
  holds a lock on `serve.lock` in the state folder for as long as it
  runs (not its process id, which can be reused). One server per state
  folder: a second `serve` there exits 1.

## Build

```
zig build           # zig-out/bin/spendmcp
zig build test      # unit tests, then scripts/smoke.sh against spendmcp-standin-keygate
```

Zig 0.17.1, the standard library only. spendmcp has no build dependency
on keygate; it runs the `keygate` program. The tests use
`spendmcp-standin-keygate` (built for the tests, not installed): it
records its standard input to the file `STANDIN_KEYGATE_STDIN` names,
waits `STANDIN_KEYGATE_MS` (200 ms by default) and answers
`STANDIN_KEYGATE_ANSWER` (`{"ok":true,"outcome":"paid"}` by default).
They never run the real keygate or touch its store.
