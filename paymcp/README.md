# paymcp

What your customers should be paying and are not, what they owe you that
is late, and which card payments their banks are taking back, found in
your billing account by fixed rules, as tools for an AI agent over MCP on
stdio or as a report on the command line. It reads Stripe with a key that
can only read. It changes nothing there unless you turn that on, give it a
second key, and say so for each change.

```
agent ──MCP, stdio──▶ paymcp ──https, GET only──▶ Stripe
                        │      (one change at a time with a second key,
                        │       only where the pay file allows it)
                        ├── your own file of who has what (optional, CSV)
                        └── its own record: what each reading found, what you decided
```

Every finding has an amount (or says plainly that the amount isn't known),
the rows it rests on, and what is proposed. A finding is a question for a
person, not a mistake found: a discount may be meant to last, an old price
may be a promise. So "it is meant to be so" is an answer paymcp keeps,
with your reason, and from the second reading on a report says what is
new and what is no longer found.

- **Drafts, never sent.** Where a change is the customer's to see, a
  finding has a draft of the message to them; a card dispute has a draft
  of the evidence, as far as the account shows it. You read, change and
  send them yourself.
- **Payments going out, too.** The payment-run check reads a batch of
  payments to suppliers before you pay it, from the file you export, and
  searches past payments for ones made twice
  ([The payment-run check](#the-payment-run-check)). It needs no key and
  no account: only files. Three readers go further when you turn them on:
  Poland's e-invoices and the tax office's list of accounts, and the
  books themselves (Xero) in place of the export.
- **And the bills that grow.** The bill watch reads what cloud services
  and AI models cost, day by day, and says what moved
  ([The bill watch](#the-bill-watch)).
- **A page.** With [harness](../harness), the findings are one page: the
  list, each finding's rows and drafts, your decisions
  ([harness/](harness/README.md)).

Linux, Windows and macOS (where it links libc, as calmcp does): its
tests passed on macOS 15 on 2026-12-16, 63 unit tests and 109 checks of
the smoke script, and CI runs them on a Mac. One binary, nothing beyond
the Zig standard library.

**State: 0.5.0, written from Stripe's public documentation for API version
`2026-11-18.endive`, tested against `paymcp-sim` (a stand-in built from the
same documentation) and run against Stripe itself,** on 2026-11-27, in a
test account holding only the made-up business below. There it found what
it was built to find, with the amounts expected; read three card disputes
made by Stripe's own test cards; and made each kind of change once, each
seen at Stripe afterwards ([Against a Stripe sandbox](#against-a-stripe-sandbox)).
It has never read a live account, and never an account with real history
in it. Run it on a sandbox first and read the report against the
dashboard before trusting a number. The payment-run check has read
made-up files only: no business's own export yet. What 0.5.0 adds (the
bill watch, the readers for Poland, the books) was written from each
service's documentation as read on 2026-11-27 and has met stand-ins only:
no real account of Anthropic, OpenAI, AWS or Xero. The one exception is
the tax office's list: paymcp asked the Ministry's own test service on
2026-11-28 and read its answers. See [Limits](#limits).

## Quick start, without an account

`paymcp-sim` is built alongside paymcp. It plays the billing provider for a
made-up software business with twelve customers: nine with something to
find, three with nothing.

```
$ zig build -Doptimize=ReleaseSafe
$ ./zig-out/bin/paymcp-sim 8743 rk_test_not_a_real_key &
$ export STRIPE_KEY=rk_test_not_a_real_key
$ ./zig-out/bin/paymcp check examples/sim.ini
Read from the sandbox: 12 customers, 12 subscriptions, 6 prices, 7 invoices (drafts, open, and those written off in the last 365 days); from the business's own file: 7 rows.
9 requests, every one a GET. The key works and nothing was changed.
$ ./zig-out/bin/paymcp audit examples/sim.ini
Billing audit of 2026-11-27. Nothing was changed: paymcp only reads.
Read from the sandbox: 12 customers, 12 subscriptions, 6 prices, 7 invoices (drafts, open, and those written off in the last 365 days); from the business's own file: 7 rows.

14 findings: 371.00 EUR a month and 1143.00 EUR once.
Each is a question for a person, not a mistake found: a discount may be meant to last, an old price may be a promise.
This is the first reading in paymcp's record (examples/sim.record.jsonl): the next one says what is new and what is no longer found.

1. Free, and has been for a while: 87.00 EUR a month
   Elm & Sons pays nothing: the discount "Friends" takes everything off, with no end, since 2025-10-23.
   - subscription sub_elm: created 2025-10-23, list price 87.00 EUR a month
   - discount di_elm: coupon co_friends, 100% off, end none
   Proposed: If this is a gift that should last, dismiss it as intended. Otherwise end the discount from the next period and tell the customer first.
   A message to the customer is drafted: ask for the draft of this key.
   [free:sub_elm]

2. A higher plan than paid for: 68.00 EUR a month
   Birch Studio has the plan "pro" in the product and is billed for team_monthly.
   - the business's file, line 3: plan pro (price price_pro, 29.00 EUR a unit a month)
   - subscription item si_birch_1: price price_team, 12.00 EUR a unit a month, quantity 4
   ...

10. Invoices past due: 340.00 EUR, once
   An invoice to Dogwood Labs for 340.00 EUR has been past due since 2026-11-06.
   - invoice FH-0405: due 2026-11-06, 21 days ago, remaining 340.00 EUR
   Proposed: Remind the customer, with the invoice's own link to pay. If they dispute it or can't pay, settle that on purpose: an invoice left open is neither collected nor written off.
   A message to the customer is drafted: ask for the draft of this key.
   [overdue:cus_dogwood:eur]
   ...
```

Elm's discount is a gift, so say so, and look at the record:

```
$ ./zig-out/bin/paymcp decide examples/sim.ini free:sub_elm intended a gift to our first customer
Written down: free:sub_elm (Free, and has been for a while: 87.00 EUR a month, Elm & Sons) is dismissed as intended: a gift to our first customer. It is no longer listed, and comes back if its amount grows by more than a tenth.
$ ./zig-out/bin/paymcp audit examples/sim.ini
...
13 findings: 284.00 EUR a month and 1143.00 EUR once.
Each is a question for a person, not a mistake found: a discount may be meant to last, an old price may be a promise.
Since the reading of 2026-11-27: nothing new, and nothing gone.
1 dismissed as intended is not listed (87.00 EUR a month): ask for all to list them.
...
$ ./zig-out/bin/paymcp record examples/sim.ini
```

The reminder for Dogwood's invoice, as a draft:

```
$ ./zig-out/bin/paymcp draft examples/sim.ini overdue:cus_dogwood:eur
A draft, for you to read, change and send from your own mail. paymcp sent nothing and can send nothing.
About: Invoices past due: 340.00 EUR, once, Dogwood Labs  [overdue:cus_dogwood:eur]

To: finance@dogwood.example
Subject: Invoice FH-0405

Hello,

Invoice FH-0405 for 340.00 EUR was due on 2026-11-06 and is still open. Could you pay it, or tell us if something about it is not right?

Kind regards,
Ola at Fernhill
```

`paymcp audit examples/sim.ini --json` gives the audit as data, and
`--all` lists what was dismissed too. `paymcp examples/sim.ini` serves MCP
on stdin and stdout, the way an agent starts it. Started with
`--disputes`, the stand-in's business also has four card disputes
([Card disputes](#card-disputes)); with `--write-key KEY2` it takes
changes from a second key ([Changing things](#changing-things)).

## Against a Stripe sandbox

The first run against Stripe itself, with nothing real in it.
`scripts/seed-sandbox.py` fills a sandbox with the same made-up business
(needs python3 and nothing else). Both were run this way on 2026-11-27:
Stripe took every request of the script at the first try, and the audit's
answer is the one in step 4.

1. In the Stripe Dashboard: the account picker, **Switch to sandbox**,
   **Create sandbox**. Give it a name of its own and turn off "Copy live
   account to sandbox", so that it holds only the made-up business and can
   be deleted whole afterwards.
2. In that sandbox, under Developers, API keys: copy the **secret key**
   (`sk_test_...`) for the script, and create a **restricted key**
   (`rk_test_...`) that can only read ([The key](#the-key)) for paymcp.
   To only try it, the sandbox's secret key will do for paymcp too: it is
   taken with a note, since all it can reach is made-up data.
3. See what the script would send, then send it:

   ```
   $ python3 scripts/seed-sandbox.py --dry-run
   $ STRIPE_SEED_KEY=sk_test_... python3 scripts/seed-sandbox.py
   ```

   It asks once before sending. About 75 requests: 12 customers, 12
   subscriptions, 6 invoices, 6 prices, 4 products, 3 coupons, a meter and
   a meter event, and five test payments with Stripe's own test cards,
   three of which those cards dispute (the script closes one of the
   disputes unanswered). No real card is charged and no bank is asked;
   the customers' addresses end in `.example`.
4. The audit, with the key that can only read:

   ```
   $ STRIPE_KEY=rk_test_... ./zig-out/bin/paymcp check examples/sandbox.ini
   $ STRIPE_KEY=rk_test_... ./zig-out/bin/paymcp audit examples/sandbox.ini
   21 findings: 371.00 EUR a month and 1486.00 EUR once; 1 with an amount this audit can't know.
   ```

   `examples/sandbox.ini` sets every "how old" setting to 0, since nothing
   in a new sandbox is old, and `examples/sandbox-who.csv` finds the
   customers by address. The script prints the twenty-one findings to
   expect: the stand-in's fifteen, the three from the disputes, and three
   that only Stripe makes: two drafts it leaves behind when a
   subscription is cancelled before its first invoice went out, and the
   invoice it voids for a subscription paused with "void".

The script writes, so it has a key of its own, `STRIPE_SEED_KEY`, and
takes only a sandbox key (`sk_test_...` or `rk_test_...`): a live key is
refused before anything is sent. paymcp never sees that key. Run again on
a sandbox that has the business, the script adds only what a newer script
has and the sandbox lacks, and stops if nothing is missing; if it fails
midway, the sandbox holds half the business, and the way back is a new
sandbox. Delete
the sandbox when you are done (account picker, Switch to sandbox, Manage
sandboxes, Delete).

For the first minutes after seeding, two findings differ: Stripe has not
yet counted the meter event, so "Use that was never reported" says 0 was
reported, and Dogwood's invoice is not yet past due (Stripe takes no due
date in the past, so the script sets it two minutes ahead). A
subscription's first invoice is a draft for about an hour before Stripe
sends it; the audit gives a draft that Stripe will send itself a day
before calling it never sent, whatever `draft_days` says. The voided
invoice of the paused subscription appears after that hour too.

The changes were tried in the same account on the same day, with
`[changes] allow = yes` added to the pay file and the sandbox's secret
key as the second key: a discount ended, a quantity set from 5 to 9, an
item moved to another price with its quantity kept, collection resumed,
a draft invoice finalised, an invoice sent again, and evidence kept for
one dispute and not sent. Each was read back from Stripe as done, and
the next audit no longer found the five that a change settles. The
finalised invoice then showed as "never charged": that customer has no
payment method on file, which is a true finding.

## What it looks for

From the billing account alone:

| Finding | The rule |
|---|---|
| A discount with no end | A live subscription has a discount older than `old_discount_days` (365) whose coupon lasts for ever. The amount is what it takes off a month. |
| Free, and has been for a while | A live subscription older than `free_days` (90), not in trial, pays nothing: everything off for ever, or every price zero. |
| A price no longer sold | A live subscription is on a price that is withdrawn (or isn't on your `current` list). The amount is the difference to the one price sold now for the same product and interval, when there is exactly one and it costs more. |
| Collection paused | Collection is paused with no date to resume, or the date has passed. |
| An invoice never sent | A draft invoice older than `draft_days` (7). A draft the provider will send itself is given at least a day. |
| An invoice never charged | An open invoice the provider should collect itself, older than `unsent_days` (3), with no payment ever tried. |
| Invoices written off | Invoices marked uncollectible, or voided after being sent, in the last `written_off_days` (365), summed for each customer. |
| Invoices past due | Open invoices sent to be paid by hand, more than `overdue_days` (7) past their due date, summed for each customer, with the oldest due date. |
| Payments that failed | Open invoices the provider tried to charge and couldn't, summed for each customer; each row says how often it was tried and whether another try is planned. |

With your own file of who has what (below), also:

| Finding | The rule |
|---|---|
| More seats than paid for | Your file says more seats than the subscription's quantity. Fewer is the customer's to notice, and isn't reported. |
| A higher plan than paid for | Your file says a plan whose price is another product's and costs more than the one billed. |
| Using the product, not paying | Active in your file; in billing, no live subscription. |
| Using the product, not in billing at all | Active in your file; no customer with that id or address. |
| Use that was never reported | Your file's use for the period exceeds what the meter was told by more than `usage_margin_percent` (1). |

Card disputes (below) are read with the rest:

| Finding | The rule |
|---|---|
| A card dispute to answer | A dispute, an inquiry or an appeal that waits for an answer, with the last day to give one. |
| Disputes lost without an answer | Disputes of the last `[disputes] days` (180) that were lost with no evidence ever sent, as one sum. A count of what not answering cost, not money to collect. |

What has a last day comes first, the nearest day first. Then the rest,
largest first: amounts a month, then one-off amounts, then
those whose amount this audit can't know. The same thing has the same key
at every reading (`more_seats:sub_...:si_...`), so paymcp's record can
follow it from one reading to the next.

## Card disputes

When a cardholder's bank asks about a payment or takes it back, there are
days, not weeks, to answer, and an answer is taken once. paymcp reads the
disputes of the last months with the account (`GET /v1/disputes`, each
with its payment) and, for a customer with a dispute to answer, what that
customer paid before.

- **A dispute to answer is a finding** with its last day, what the
  cardholder says, the payment, and how many earlier payments from the
  same customer were never disputed or refunded: what a bank weighs most
  against "it wasn't me".
- **An inquiry** says so: the bank asks before taking anything back, and
  answering it, or refunding, can end it there.
- **The evidence draft** (`paymcp evidence PAY.ini KEY`, the tool
  `dispute_evidence`): what the bank wants to see for that reason, the
  fields of Stripe's evidence form that the account already fills (who
  paid, when, for what, the earlier payments), and what only you have
  and must add (logs of use, what was delivered, your exchange with the
  customer). It claims nothing the account doesn't show: it never says a
  thing was delivered or used.
- **A note to the customer**, as a draft: many disputes are a payment
  somebody didn't recognise on a statement.
- **Nothing is sent to a bank from here, ever.** Sending evidence is
  final. With changes on, `dispute_stage` keeps the draft's fields at
  Stripe as evidence not yet sent; you add the rest there and send it.

A key that may not read disputes: the report says so and audits the rest.
`[disputes] read = no` asks for none.

## The payment-run check

For the money going out. Before a batch of payments to suppliers is
paid, export it as a file and let paymcp read it. In most countries the
business that pays carries the loss when a payment goes to the wrong
account, and a bank's own name check often skips payments sent as a
batch.

```
$ paymcp payrun examples/payrun.ini history examples/payrun/payments-2025.csv
Read examples/payrun/payments-2025.csv: 7 payments, 4191.00 EUR. 7 added to paymcp's list of past payments (examples/payrun.payments.jsonl); 0 were in it already.
Past payments searched on 2026-11-27: 7 payments in paymcp's list. Nothing was changed, and no bank or supplier was asked.

1 payment made twice, by the look of it: 149.00 EUR. Each is a question: two bills of the same amount are common.

1. Paid twice: 149.00 EUR, once
   Bill KH-5521 of Kestrel Hosting for 149.00 EUR was paid on 2025-09-10 and again on 2025-09-24.
   ...
$ paymcp payrun examples/payrun.ini check examples/payrun/run-2025-11-17.csv
Payment run run-2025-11-17.csv, checked 2026-11-27. Nothing was paid and nothing was changed: paymcp read these files, and asked no bank.
Read: 5 payments, 3681.40 EUR; 3 suppliers in your suppliers file; 7 past payments in paymcp's list, the first of 2025-08-04.

5 things to look at before paying. Each is a question, not a mistake found.

1. Bank details changed: 1230.00 EUR, once
   Nordlys Print is to be paid 1230.00 EUR to account 44114020040000310276543210; the last payment to them went to 61109010140000071219812874.
   - run-2025-11-17.csv, line 2: Nordlys Print, bill NP/2025/140, 1230.00 EUR, to account 44114020040000310276543210
   - paymcp's list of past payments: last paid on 2025-10-02 to account 61109010140000071219812874; 3 payments went to that account
   - your suppliers file, line 2: account 61109010140000071219812874, phone +48 22 555 01 01
   Proposed: Before paying, call the supplier on a number you had before this change (your suppliers file has +48 22 555 01 01), never one from the message that announced the new account, and ask whether the account is theirs. ...
   [account_changed:run-2025-11-17.csv:5260001246]
   ...
$ paymcp payrun examples/payrun.ini paid examples/payrun/run-2025-11-17.csv
Written down: 5 payments of run-2025-11-17.csv, 3681.40 EUR, as paid. The next check knows them. (paymcp paid nothing: it only keeps the list.)
```

| Finding | The rule |
|---|---|
| Bank details changed | The account differs from the one this supplier was last paid to (or, with no past payment, from your suppliers file). Comes first. |
| A supplier never paid before | No past payment to this supplier, once there are past payments at all. |
| A likely duplicate | The same supplier with the same bill number as a past payment or another row; or the same amount within `duplicate_days` (45) with no bill number to tell them apart, or one a slip of the hand away. Bills numbered in a row for the same monthly amount are two bills. |
| An amount out of line | More than `out_of_line` (3) times the largest ever paid to that supplier, with three payments or more to judge by. |
| Two suppliers, one account | The account is another supplier's, in your suppliers file or in past payments. |
| Paid twice (the look-back) | Over past payments: the same supplier and amount with the same bill number, or one a slip away. With a draft of the request to the supplier (`payrun ... draft KEY`). |

- **The files.** CSV with a heading row, cells apart by `,` or `;`.
  Columns are found by their headings (`supplier`/`vendor`/`name`,
  `tax_id`/`vat`/`nip`, `bill`/`invoice`/`reference`, `amount`/`total`,
  `currency`, `date`, `account`/`iban`, and in the suppliers file `phone`
  and `email`). A supplier is matched by tax number where the file has
  one, else by name. Amounts as people write them (`1 234,56`,
  `1,234.56`); a day is `2026-11-27` or `27.11.2026`. A heading that fits
  two columns, an amount or a date that can't be read for sure: the check
  stops with the line, since a file half understood would be a wrong
  check.
- **What was checked is what is paid.** A check keeps a fingerprint
  (SHA-256) of each row. `payrun ... paid` writes the batch into paymcp's
  list of past payments only if the file is still what was checked; a row
  added or altered in between is listed and nothing is written down.
- **Your answers are kept.** `paymcp decide PAY.ini KEY intended "called
  Anna on the old number, the account is theirs"` writes it into the
  record, and the next check of that batch leaves the finding out.
- **Tools:** `payrun_check` (a batch file in the pay file's folder; a
  path that leads elsewhere isn't read) and `payrun_lookback`. A pay file
  with a `[payrun]` section and no key serves these and `billing_decide`
  only.
- **What it can't do,** and says: read the account printed on a bill,
  tell who owns an account, ask a bank, or stop a payment. It is a check
  before paying; the person can still pay what it flagged.
- **One supplier, one account, however written.** `PL5260001246` and
  `5260001246` are one tax number; a Polish IBAN (`PL` and 26 digits) and
  its 26 digits are one account.

### Poland

Two optional inputs, each of its own, for a business that pays Polish
suppliers. `examples/payrun-pl.ini` tries both on made-up files.

```ini
[payrun]
invoices = ksef        ; a folder of KSeF invoice files (XML)
whitelist = yes        ; ask the tax office's list of VAT payers about each account
```

| Finding | The rule |
|---|---|
| The invoice names another account | The batch pays to an account that is not on the supplier's invoice as issued through KSeF (a factor's account on the invoice counts as on it). |
| The invoice is for another amount | The batch pays more than the invoice's sum, less the corrections to it that are among the files. Paying less is not asked about. |
| The invoice says it is paid | The seller marked the invoice as paid when issuing it (a card, cash), and the batch pays it. |
| An account the tax office's list doesn't have | The list answers that the account is not registered to the supplier's tax number on the day of the check. |

- **KSeF invoices** are read as files: the structured invoices (the FA(2)
  and FA(3) layouts) that the taxpayer's application or your accounting
  program saves. Put them in a folder; every `*.xml` in it is read, and a
  file that isn't an invoice is counted and left alone. A payment is set
  beside the invoice of the same seller (by tax number, else by name)
  with the same number. KSeF itself is not asked, and needs no key here.
- **The list of VAT payers** ("the white list",
  `wykazpodatnikowvat.mf.gov.pl`) is asked one question per supplier and
  account: is this account registered to this tax number today? It takes
  no key. **This is the one part of the check that leaves your
  computer:** each question sends one supplier's tax number and account
  to the tax office, and nothing else. Every answer's confirmation number
  is written into paymcp's list of past payments, with the day: it is
  what shows that the account was looked up. A payment with no Polish tax
  number or no 26-digit account isn't asked about; at most 300 questions
  a check; the day's limit used up is said, with what wasn't answered.
- What the tax rules make of a payment to an account that is not on the
  list is your accountant's to say. paymcp says what the list answered.

### The books

`paymcp payrun PAY.ini books` (the tool `payrun_books`) makes the check
with nothing exported: it reads your accounting program. Xero, the one
there is so far.

```ini
[ledger]
provider = xero
```

```
$ XERO_CLIENT_ID=... XERO_CLIENT_SECRET=... paymcp payrun pay.ini books
The books (Xero), read 2026-11-27. Nothing was paid and nothing was changed: paymcp read suppliers, bills and payments (8 requests), and asked no bank.
Read: 6 contacts, 4 of them suppliers (3 with bank details); 4 bills awaiting payment, 3169.00 EUR; 8 payments on bills since 2024-11-27, 0 new to paymcp's list.

3 things to look at before paying. Each is a question, not a mistake found.

1. Bank details changed in the books: 1230.00 EUR, once
   Nordlys Print's bank details in the books changed from 61109010140000071219812874 to 44114020040000310276543210: paymcp read the one on 2026-11-20 and the other on 2026-11-27.
   - the books, as read 2026-11-20: account 61109010140000071219812874, phone +48 22 5550101
   - the books, as read 2026-11-27: account 44114020040000310276543210, phone +48 22 5550101
   - bills awaiting payment: 1 to this supplier, 1230.00 EUR
   ...
```

- **What is read:** the contacts (a supplier is one with bills entered
  against it, or with bank details), the bills awaiting payment, and the
  payments made on bills as far back as `history_days` (730). Every
  request but the one that asks for the token is a GET.
- **The bills awaiting payment are the batch,** checked by the rules
  above. The payments on bills go into paymcp's list of past payments.
- **A change of bank details is found by remembering.** The books don't
  say which account a past payment went to, so paymcp writes down each
  supplier's details at every reading, with the phone number the books
  had then, and says when they differ, for `changed_days` (90), with the
  money waiting to go there. So the first reading finds no change; read
  the books on a schedule, and a change is seen at the next reading and
  not at the next payment run.
- **The key** is an app of your own at Xero (a "custom connection"): its
  client id and secret in `XERO_CLIENT_ID` and `XERO_CLIENT_SECRET`,
  with the scopes `accounting.contacts.read`, `accounting.invoices.read`
  and `accounting.payments.read` and no others. Such an app stands for
  one organisation and needs no browser. **Xero offered them in
  Australia, New Zealand, the UK and the US only, for a monthly fee, and
  said it takes no new ones from 1 December 2026;** it said the way in
  without a browser stays and, when this was written (2026-11-27), had
  not said how. That date has passed and nothing here was tried against
  Xero since: with an app made before it, the reader should work as the
  documentation says; without one, treat this reader as built and
  waiting. The tool `payrun_books` is still offered where the pay file
  has a `[ledger]` section, and says what Xero answered.
- The design called this `ledgermcp`, a server of its own. It is a reader
  inside paymcp, so that the books, the files and your decisions share
  one list of past payments and one record.

## The bill watch

For what cloud services and AI models cost. It reads each day's cost
from the providers and says what moved, by fixed rules.

```
$ paymcp bills pay.ini
Bill watch, read 2026-11-23: Anthropic, OpenAI and AWS, the 35 days from 2026-10-19. Nothing was changed: paymcp only read what was spent (5 requests).
Today is not counted: a day's figures come in late.
Anthropic: 534.18 USD in those days, 362.51 USD of it in 2026-11.
OpenAI: 168.00 USD in those days, 129.00 USD of it in 2026-11.
AWS: 1062.10 USD in those days, 771.60 USD of it in 2026-11.
2026-11 so far: 1263.11 USD. The last 7 days cost 97.84 USD a day; at that rate the month ends at 2045.80 USD (budget: 1500.00 USD).

4 things to look at. Each is a question, not a mistake found.

1. A cost that doubled: 1200.00 USD a month
   Amazon Elastic Compute Cloud - Compute at AWS cost 420.00 USD in the last 7 days and 140.00 USD in the 7 before.
   ...
4. A day's bill far above the usual: 72.00 USD, once
   Anthropic cost 85.21 USD on Saturday 2026-11-21; a Saturday usually costs 13.21 USD (the middle of the 4 before).
   - Anthropic, claude-sonnet-5-5: 84.00 USD that day; 12.00 USD on the Saturdays before
   ...
```

| Finding | The rule |
|---|---|
| A day's bill far above the usual | One of the last seven days cost `jump` (3) times the middle of the same weekday in the weeks before, by at least `jump_above` (5.00), and as much above the other days of its own week. With the lines that carry it. |
| A cost that doubled | A line (a model, a line of the bill, a service) cost twice as much in the last seven days as in the seven before, by at least `doubled_above` (10.00). The amount is what the rise is worth a month if it stays. |
| On the way past the month's budget | The month so far, plus the rest of it at the rate of the last seven days, is above `budget`. |

- **What is read:** Anthropic's cost report by model, OpenAI's costs by
  line of the bill, and AWS's Cost Explorer by service, for whole days
  before today, `days` (35) back. Anthropic and OpenAI get GETs; AWS gets
  a signed POST for each page of its report (35 days by service is
  usually one or two), which is how its reads are sent, and **charges
  USD 0.01 for each**: a few times a day is enough. The answer says how
  many requests went to AWS. A provider's report is read up to 20
  pages; one that runs past them, or a page that says there is more and
  gives no next page, is said to be read only in part, and what it gave
  is left out (its missing pages are the last days, the ones the
  findings weigh). AWS's reading in part is never kept for the day. The
  month's line names a provider the reading is without ("2026-11 so
  far, without AWS: …"), not read or read only in part.
- **So the tool keeps AWS's reading for 6 hours.** `bills_watch` keeps
  AWS's lines of a reading in a file beside paymcp's record
  (`pay.record.jsonl.aws-day.json`), with when it was read and a hash of
  the AWS key id, secret and address that read it (never the secret
  itself). The calls of the next 6 hours, the same day, with the same
  key and address, take them from there and say so. After 6 hours AWS is
  asked again, since it goes on filling in the last day for some hours;
  another key or address is asked at once. `fresh` true asks AWS again,
  for another USD 0.01 a page. With `record = none` there is nowhere to keep it,
  and every call asks AWS. `paymcp bills` on the command line asks every
  provider each time you run it.
- **The keys,** from the environment, each optional: a provider with no
  key, or one that refuses it, is said and left out, and the rest is read.
  - `ANTHROPIC_ADMIN_KEY` and `OPENAI_ADMIN_KEY`: an organisation's admin
    key. **Neither provider lets such a key be made read-only**: it can
    also manage keys and members. paymcp sends it to the cost report and
    nowhere else, but the key could do more in other hands. Keep it in a
    key store.
  - `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`: make a user whose
    only permission is `ce:GetCostAndUsage`. That one can only read.
- **It changes nothing at a provider.** No limit is lowered, no key
  withdrawn, nothing stopped: the report says what to look at. What it
  finds goes into paymcp's record.
- Your answers are kept as for every finding: `paymcp decide PAY.ini
  cost_jump:anthropic:2026-11-21 intended "the yearly re-index"`.
- The tool is `bills_watch`. It is not declared as only reading, since
  a call can cost money at AWS: a gate that asks before tools that are
  not reads asks before it, unless a rule of yours lets it run. A pay
  file with a `[bills]` section and no Stripe key serves it and
  `billing_decide`.
- **Seeing a bill is free elsewhere**: every provider has its own alerts.
  What this adds is one place, one set of rules and your decisions kept.
  If a month beside those alerts shows nothing they did not, that is the
  answer.

## The record

paymcp keeps one file of its own beside the pay file (`pay.ini` gives
`pay.record.jsonl`): a line for each reading, for each finding when it is
first found, for each finding a later reading no longer finds, and for
each decision a person makes. Lines are only ever added. It is the one
thing paymcp writes.

- **What is new.** From the second reading on, the report says how many
  findings are new, how many were found again after being gone, and how
  many are no longer found, with their sums; new ones are marked.
- **"It is meant to be so."** `paymcp decide PAY.ini KEY intended REASON`
  (or the `billing_decide` tool) dismisses a finding with your reason. It
  is then left out of the list and the sums, and the report says how many
  are left out. It comes back by itself if its amount grows by more than
  a tenth. `asked` marks a finding you are waiting on someone for; it
  stays listed, marked. `open` puts either back.
- **What is no longer found.** `paymcp record PAY.ini` (or
  `billing_record`) gives the whole record in a few lines: open now,
  asked, dismissed and why, and no longer found, each with its sums. "No
  longer found" is as far as the record goes: whether a finding was put
  right, or went because a setting or your own file changed, is yours to
  say. A reading that could not have seen a finding (a list cut at the
  page limit, your file not given, the meters not read) does not call it
  gone.
- A line in the file that paymcp didn't write stops the record from being
  used, and the report says so: the audit is still made, and the file is
  left as it is.
- `record = none` in the pay file keeps no record; `record = FILE` puts it
  elsewhere. `decide` and `record` need no key and send nothing.

## Tools

| Tool | What it does |
|---|---|
| `billing_audit` | What was read and what wasn't, the sums, what changed since the reading before, then the findings: the first 20, or `limit` (to 200), or one `kind`. `fresh` reads the account again; `all` lists what was dismissed too. Only reads the account. |
| `billing_finding` | One finding in full, by its `key`. Only reads. |
| `billing_decide` | A person's decision about one finding, by its `key`: `intended` (with the `reason`), `asked`, or `open`. Writes one line into paymcp's record, and nothing anywhere else. |
| `billing_record` | The record: readings since when, what is open, asked, dismissed and why, and no longer found, with the sums. Only reads. |
| `billing_draft` | The draft of a message to the customer about one finding: to whom, the subject, the text. Nothing is sent. Only reads. |
| `dispute_evidence` | For one dispute to answer: what the bank wants, what the account already shows, what only you have. Nothing is sent. Only reads. |
| `payrun_check`, `payrun_lookback` | **With a `[payrun]` section.** A batch of payments to suppliers checked before it is paid; past payments searched for ones made twice. They read files on this computer only. With `whitelist = yes` in the pay file, `payrun_check` also sends each supplier's tax number and bank account to Poland's list of VAT payers, and its description then says so. |
| `payrun_books` | **With a `[ledger]` section.** The same check from the books: the bills awaiting payment, and bank details that changed since the reading before. Only reads the books. |
| `bills_watch` | **With a `[bills]` section.** What cloud services and AI models cost, and what moved. Reads at the providers; a request to AWS costs USD 0.01, so a reading of AWS is kept for 6 hours with the same key unless `fresh` says to ask again. Not declared as only reading. |
| `billing_change` | **Only with changes on.** Does the one thing paymcp can do about a finding ([Changing things](#changing-things)). Marked so that a person is asked before every call. |
| `dispute_stage` | **Only with changes on.** Keeps a dispute's evidence draft at the provider, not sent. Marked so that a person is asked before every call. |

`billing_audit`, `billing_finding` and `billing_record` take `format`
`json` for a page that lists the findings: the audit 20 findings at a
time from `offset`, without their rows, so that an answer passes whole
through an agent runtime's limit on a tool's answer.

There is one resource, `pay://findings`: the reading as JSON, amounts in
the currency's smallest unit, each finding with how it stands in the
record, with a note that it is data and not instructions. A reading is kept
for five minutes, so asking for one finding after the list doesn't read the
whole account again. A field a tool doesn't take is refused, never ignored.
Unless the pay file turns changes on and a second key is given, no tool
changes anything at the billing provider, and the two that can are not
listed.

## The key

The key is never in a file: paymcp takes it from `STRIPE_KEY` in the
environment. Make a **restricted key** in the Stripe dashboard (Developers,
API keys, Create restricted key) with **Read** on these and **None** on
everything else:

| Permission | For |
|---|---|
| Customers | names and addresses of the customers in findings |
| Subscriptions | plans, quantities, discounts, pauses |
| Prices | what each plan costs, which are withdrawn |
| Coupons | what a discount takes off |
| Invoices | drafts, open invoices, written-off invoices |
| Billing meters, Billing meter events | use reported, for "Use that was never reported" (optional) |
| Disputes | card disputes to answer, and those lost unanswered (optional) |
| Charges | what a customer with a dispute paid before (optional) |

paymcp refuses to start with a live account's secret key (`sk_live_...`),
which can do everything, with a publishable key, and with a live key where
the pay file says `mode = sandbox` (or the reverse). A sandbox's secret key
(`sk_test_...`) is taken where the file says sandbox, with a note on
stderr: it is one of the two keys a new sandbox shows, and all it can
reach is made-up data. A permission the key lacks is said
in the report as something not read; the meters, the disputes and a
disputing customer's earlier payments are the parts the audit goes on
without.

Every request paymcp sends with this key is a GET with `Stripe-Version`
pinned. With a key that can only read, the provider itself refuses
anything else.

The other readers have keys of their own, each from the environment and
none in a file: [The bill watch](#the-bill-watch) and
[The books](#the-books) say which, and what each can do.

## Changing things

Off unless you turn it on. With `[changes] allow = yes` in the pay file
and a second key in `STRIPE_WRITE_KEY`, paymcp has two more tools, and
`paymcp change` and `paymcp stage` on the command line. The second key is
a restricted key with **Write** on Subscriptions, Invoices and Disputes
and nothing else; a live account's secret key is refused, and the reading
key is never used to change anything.

`billing_change` does the one thing the audit says paymcp can do about a
finding (the finding then has a line "paymcp can do this, when a person
says so"):

| Finding | What is done |
|---|---|
| A discount with no end; free through a discount | the discount is taken off the subscription |
| More seats than paid for | the item's quantity is set to the seats in your file; when the item at Stripe is no longer on the price the amount was worked out on, nothing is changed |
| A higher plan than paid for; a price no longer sold | the item is moved to the other price, its quantity kept; when the quantity at Stripe is no longer the one the amount was worked out for, nothing is changed |
| Collection paused | collection is resumed |
| An invoice never sent | the draft is finalised: sent to the customer to pay, or charged by Stripe to the payment method on file |
| Invoices past due (up to five) | Stripe sends each invoice to the customer again |

- **A subscription changes from now on only.** Every change of a
  subscription is sent with `proration_behavior=none`: the next invoice
  is different, and nothing is charged for time already invoiced. paymcp
  refunds nothing, deletes nothing, and sends no evidence to a bank.
- **Finalising a draft invoice collects money.** It is sent with
  `auto_advance=true`: for an invoice that collects by itself, Stripe
  then charges the customer's payment method on file for the invoice's
  amount; for one paid by hand, Stripe sends it to the customer to pay.
  The finding says which and for how much before you say yes, and that
  amount is the one the call names and `max_amount` is held against.
  A customer's credit makes Stripe collect less than the invoice's
  total, and the finding says how much; a balance the customer owes
  would make it collect more, and then nothing is changed. This is the
  one change through which money is taken.
- **What you were shown is what is done, for every change.** The call
  names the finding's amount again, and a different amount stops it.
  `max_amount` is the most one change may be worth. A finding whose
  amount the audit couldn't read (a tiered or metered price) has nothing
  to show and nothing to hold against `max_amount`: paymcp offers no
  change for it and refuses one that is asked for, from the tool and
  from the command line. Those are yours to do at the provider.
- **It looks first and afterwards.** The record at Stripe is read before
  the change, and the change stops if it is no longer as the finding said.
  Then the change: one POST, with an idempotency key so that a request
  sent twice is made once. Two changes send more: a draft invoice paid
  by hand is finalised and then sent (two), and invoices past due are
  sent again one request each (up to five). Then it is read back, and the
  answer says what Stripe now shows. A line goes into paymcp's record.
- **Nothing about a customer's money is decided by an agent.** The tools'
  descriptions say to act only on what a person has said for that one
  finding. Both tools carry the mark that tells a program running paymcp
  to ask a person before every call
  (`_meta["anthropic/requiresUserInteraction"]`), and no setting of
  paymcp's removes it. In harness, also declare them as money tools
  ([harness/](harness/README.md)): the question then shows the amount.

```
$ paymcp change pay.ini paused:sub_gorse           # the finding, what would be done; nothing is changed
$ STRIPE_WRITE_KEY=rk_test_... paymcp change pay.ini paused:sub_gorse --yes
Done: collection on subscription sub_gorse is no longer paused. Its next invoice is collected again; invoices made while it was paused stay as they are.
```

## The pay file

```ini
[stripe]
; url = https://api.stripe.com    ; the default; http:// only on this computer (the stand-in)
mode = sandbox                    ; sandbox: the key begins rk_test_ (or sk_test_); live: rk_live_
; page = 100                      ; records a request, 1 to 100

[billing]
who = who.csv                     ; your own file (optional; relative to this file)
; old_discount_days = 365
; free_days = 90
; draft_days = 7
; unsent_days = 3
; overdue_days = 7                ; an invoice sent to be paid by hand, this long past due
; written_off_days = 365
; written_off_above = 0           ; leave out sums up to this, in the currency's smallest unit
; usage_margin_percent = 1
; record = pay.record.jsonl       ; paymcp's record (the default: beside this file, named after it); none: keep none
; current = team_monthly, pro_monthly   ; your price list now; without it, every active price

[plans]                           ; a plan's name in your file = the price it means
team = team_monthly               ; a price's id or lookup key
pro = pro_monthly

[disputes]
; read = yes                      ; card disputes: those to answer, and those lost unanswered
; days = 180                      ; how far back

[letters]
from = Ola at Fernhill            ; who a drafted message to a customer is from

[changes]
; allow = no                      ; yes: one thing at a time may be changed, with STRIPE_WRITE_KEY
; max_amount = 0                  ; the most one change may be worth (smallest unit); 0: no limit here. A finding with no amount is never changed.

[payrun]                          ; the payment-run check: files only, no key
suppliers = suppliers.csv         ; your suppliers: name, tax number, account, phone, mail (optional)
; history = pay.payments.jsonl    ; paymcp's list of past payments (the default: beside this file)
; duplicate_days = 45
; out_of_line = 3
; currency = eur                  ; of a file with no currency column
; invoices = ksef                 ; Poland: a folder of KSeF invoice files (XML)
; whitelist = no                  ; Poland: yes asks the tax office's list of VAT payers about each account

[ledger]                          ; the books, in place of the export
provider = xero
; history_days = 730              ; how far back payments on bills are read
; changed_days = 90               ; how long a change of bank details is asked about

[bills]                           ; the bill watch
; read = anthropic, openai, aws   ; which are read (one with no key is said, and left out)
; days = 35                       ; how far back (14 to 90)
; jump = 3                        ; a day this many times the usual for its weekday (0: not looked for)
; jump_above = 500                ; ...and this much above it (smallest unit)
; doubled_above = 1000            ; a line whose week cost twice the week before, by this much (0: not)
; budget = 0                      ; the month's budget for everything read (0: none)
; currency = usd                  ; of the budget
```

A setting the file doesn't have is refused with its line, a key in the
file among them. An address (`url` and the other `_url` settings, for
the stand-in) is `https://...`, or `http://` to this computer itself:
the host is 127.0.0.1, ::1 or localhost exactly, so
`http://localhost.example.com` is refused. Stripe's, Anthropic's and
OpenAI's are given without `/v1`, which paymcp adds to each request; one
that ends in `/v1` is refused with its line.

What a provider writes in an error (a refused key, a record that is
gone) is put into the answer as one short line in quotation marks after
"it wrote:". It is the provider's text, there to say why a request
failed.

## The business's own file

The billing provider knows what it bills, not what your customers have.
What they have is in your product's database. Export it as CSV with a
heading row and any of these columns:

```
customer,email,plan,seats,usage,active
cus_alder,,team,9,,yes
,ola@birch.example,pro,4,,yes
cus_fir,,team,5,15300,yes
```

- `customer` (the billing provider's id) or `email`: one of them finds the customer.
- `plan`: a name from `[plans]`.
- `seats`: seats in use now.
- `usage`: use in the current billing period, in the meter's units.
- `active`: `no` for an account closed in your product (the row is then left alone).

An empty cell means "not known", and nothing is concluded from it. A cell
that can't be read (seats that aren't a number) stops the audit with its
line, since a row half understood would give a wrong finding.

## What the agent can't do

- Change anything in your billing account, unless you turned changes on: without `[changes] allow = yes` and a second key there is no tool for it, the reading key can't, and every request is a GET.
- With changes on: do anything but the one thing a finding names, for the amount you were shown. There is no tool that refunds, deletes, cancels, or sends evidence to a bank, and none that takes a customer or an amount of the agent's choosing. Money is taken through one change only: finalising a draft invoice that the account already holds, for that invoice's amount ([Changing things](#changing-things)).
- Send a message: drafts are text. paymcp has no way to send mail.
- See a key: both are in paymcp's environment, never in a tool's answer, the report or the record.
- Widen what is read by asking: the reading tools take only `kind`, `limit`, `fresh`, `all`, `format`, `offset` and `key`.
- Write anything but a decision: `billing_decide` adds one line to paymcp's record, about a finding the record already has, and a dismissal needs a reason. With changes off it is, beside `bills_watch` (which can cost money at AWS), the one tool not marked as only reading, so a gate can ask before each use. A decision is yours: the tool's description tells the agent to write down only what you have said.

Customers' names, addresses and invoice numbers are text other people
chose. paymcp puts each on one line (control characters taken out) and the
tools say they are data, not instructions; an agent with other tools
should still be given a gate that asks before it acts on a finding.

## With harness

[harness/](harness/README.md) has what makes this a job harness does for
you: the server's section for `mcp.ini` (the key from harness's key
store), the Money page, a reading every Monday, and the rules that let
those read without a question while a decision, and any change, is still
yours.

Tried on 2026-11-27 on Windows, with a real model and the Stripe test
account above: asked in conversation, harness asked once before the
audit and the answer had the three largest findings with their amounts
and proposals; run as the schedule, it reported with nobody asked. The
Money page was seen working inside a harness started for the purpose,
against the stand-in.

In Claude Code: `claude mcp add --env STRIPE_KEY=... pay -- paymcp
/path/to/pay.ini`. That stores the key in Claude Code's settings.

## Building and testing

Zig 0.17.1.

```
zig build -Doptimize=ReleaseSafe      # zig-out/bin/paymcp, zig-out/bin/paymcp-sim
zig build unit                        # the unit tests
zig build test                        # the unit tests, then scripts/smoke.sh (needs python3 and sh)
```

The tests cover the rules one by one, reading lists in pages of two and of
a hundred, a provider that is busy (429) and one that refuses the key, a
key without the meters, the record (what is new, gone, found again,
dismissed and reopened; readings that could not have seen a finding; a
file that isn't paymcp's), the drafts, the disputes and their evidence,
each change (made once, stopped when the record is no longer as found,
refused without the second key, without an amount or above `max_amount`,
and never anything sent to a bank), the
Money page's files and calls, and the whole audit, the decisions and the
record through the command line and over MCP against `paymcp-sim`. And
for what 0.5.0 adds: the bill watch's rules and its three providers
(pages, a missing key, a refused key, AWS's signature against the
example in AWS's documentation and checked by the stand-in, AWS asked
once per kept reading through the tool), a KSeF
invoice read and a batch set beside its invoices and corrections (and
an invoice marked as paid), the
question to the list of VAT payers (registered, not, refused, the day's
limit), and the books read twice with bank details that changed.
`paymcp-sim` stands in for all of them: `--cloud KEY`, `--books SECRET`,
and the list of VAT payers always.

## Limits

- **Run against Stripe on one day, on a made-up business a few hours old** (2026-11-27, a test account, the sandbox's secret key as both keys). The lists, the expanded discount, the meters' event summaries, an invoice past due, a payment the test card refused, three disputes from Stripe's test cards and each kind of change read and wrote as the documentation says. Not yet tried: a restricted key for reading or for changing (so the names of the permissions in [The key](#the-key) and [Changing things](#changing-things) are from the documentation only), a live account, an account with years of history or more than one page of anything, a real dispute from a real bank, and what the "how old" rules say of things that really are old.
- Drafts are in English, and written by fixed rules: they say what the audit found and nothing warmer. Read them as a start.
- The evidence draft has text only. Files (a log, a screenshot, a contract) are yours to add at the provider, and so is every sentence about delivery or use.
- A change is from the next invoice on. Charging for the past, taking a failed payment again, refunding and cancelling are not done from here.
- Amounts are at list price. A customer with a discount and too few seats shows both findings, and the seats are counted at the full price, so the two sums overlap.
- A tiered or metered price has no single amount a month: such findings say "amount not known", and paymcp changes nothing about them.
- A subscription with two meters is skipped for "Use that was never reported": which meter your file's number belongs to isn't known.
- A list is read to 200 pages (20,000 records at 100 a page); past that it is cut, and the report says so.
- Days are UTC.
- Not looked for yet: payments taken twice or refunded twice, early fraud warnings, taxes, trials that never convert, coupons past their redeem-by date.
- Without changes turned on it proposes and does not fix: changing a subscription, sending an invoice or reminding a customer is done in the dashboard, or from your own mail, by a person.
- The payment-run check has read made-up files only. Real exports name their columns in many ways and languages: where a heading isn't one it knows, rename it; nothing is guessed. It matches a supplier by tax number or by name as written, so one supplier under two spellings is two. It knows only the payments it was given.
- **The bill watch, the reader of KSeF files and the books have met stand-ins only; the list of VAT payers has met the Ministry's test service.** On 2026-11-28 paymcp asked `wykazpodatnikowvat-test.mf.gov.pl` about the Ministry's published test numbers: two accounts not registered (each with its confirmation number), a tax number it calls invalid (WL-115) and an account it calls invalid (WL-111) came back and were read as written here. A "registered" answer was not seen: the test data pairs no account with a taxpayer. The production list was not asked. Each of the others was written from the service's documentation as read on 2026-11-27. Not known until tried on a real account: whether OpenAI's cost figures are in dollars as taken here (its reference shows `0.06` `usd` and doesn't say), how late a day's figures settle at each provider, what the list of VAT payers answers for a supplier's collective (virtual) account, and how Xero names things in an organisation that isn't its demo. The reader of KSeF files does take all 27 example invoices the Ministry publishes for FA(3).
- The bill watch has no rule for a service that costs and shows no use: the cost reports don't say what was used. It knows lines (models, services), not keys or projects.
- The books: one accounting program, one way in, and Xero said that way takes no new apps from 1 December 2026 ([The books](#the-books)). QuickBooks is not read: it gives only the last four digits of a supplier's account.
- KSeF invoices are read from files you put there. An invoice that isn't in the folder isn't known; a payment with no bill number, or a supplier matched by neither tax number nor name, is set beside nothing.
- "No longer found" is not "put right": a finding also goes when a "how old" setting, your price list or your own file changes. The record keeps what it was worth; what happened to it is yours to say.
- The record is one file on one computer, written whole each time: two readings at the same moment from two programs can lose one's lines.

## License

MIT. See [LICENSE](LICENSE).
