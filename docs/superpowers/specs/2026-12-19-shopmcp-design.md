# shopmcp: planning a purchase for a purpose

2026-12-19. The owner asked for a shopping skill for harness: find what
is available, compare which offer is better, and plan the purchases as a
whole so that the parts work together for a purpose. First version:
plan, fit-check and compare, stopping before any purchase.

## What it is for

Price comparison sites compare one item at a time. What goes wrong when
building something is the set: an antenna with the wrong connector, a
supply too weak for a modem's bursts, two boards on the same pins, a
second power supply the household already had. The butler knows what the
project is for and what the household owns, so it can plan the set.

## Parts

- **shopmcp** (new, `shopmcp/`): an MCP server on stdio, Zig 0.17.1, in
  planmcp's shape. It keeps projects, checks fit and compares baskets.
  It reaches no network.
- **The skill** `plan-a-build` (`shopmcp/skills/`): purpose → needs →
  what the household has → offers from shops' pages (harness's own
  `browse`, `fetch`, `web`) → NBP rates → fit → baskets → stop.
- **Buying** stays where it is: spendmcp's `spend_request` and
  `spend_checkout`, keygate's window, the owner's Pay. shopmcp has no tool
  that buys, pays or opens a shop.

## Data

One JSON file a project, `projects/NAME.json` in the state folder,
written whole (a new file renamed over the old). A project holds its plan
(purpose, currency, country, deadline, `limits.power_budget_w`, needs,
have) and its offers. Offer ids are `o1`, `o2`, … and never reused.

Every value is checked on the way in, from a call and from the file:
names and keys of a-z, 0-9, `-` or `_`; text of bounded length with no
control characters; https addresses (http only to this computer) whose
host is the offer's domain or a name below it, or the `listed_on` site's
when the offer was seen on a price comparison site (Ceneo names the
selling shop and links to its own page: the shop stays `seller` and
`domain`, added after the same run); amounts as plain decimals
in the currency's minor units; ISO country codes; whole numbers of days.
Offers are copied from shops' pages, so they are other people's text:
kept and shown as data, and the server's instructions say so.

## Fit

Each check passes, fails, or is unconfirmed (a fact not stated). An
unconfirmed check never counts as passed.

- `requires` against a part's `spec`: a list is "one of"; `<=N`, `>=N`,
  `<N`, `>N` compare numbers; anything else is equality (text without
  regard to case; a stated list must hold the value).
- `pins`: two parts in a set listing the same pin fail. Only pins a part
  uses alone belong there; shared buses (I2C) are left out. A part with
  `uses_pins: true` and no list makes the check unconfirmed.
- `power_w` against `limits.power_budget_w`: over it fails; a part with
  no figure makes it unconfirmed unless the stated ones already go over.
- `links` (`{to, via}`): both parts must state the same `via` fact.

What the household has (`have` with `need`) takes part in the set's
checks with its own spec, and nothing is bought for that need.

## Compare

Candidates for a need: its offers that are in stock (or don't say) and
whose `requires` doesn't fail. Every combination (one offer a need) is
tried up to 50,000; sets that fail a set check are left out and counted.
Above the cap, each kind of basket is picked need by need (cheapest
alone; fastest; a seller already used), and the answer says so.

A basket's total, per seller: goods converted at the call's rate (rounded
half up, integers only), import VAT of 23% for goods from outside the EU
priced without VAT (Poland only), and shipping once: the highest the
seller's lines quote, or nothing when the seller's goods in the basket
(converted, before import VAT) reach the lowest `free_shipping_over` any
of its offers states (added after the first real run on the lantern
project, 2026-12-19, where a basket charged 13.99 PLN of shipping on
947.69 PLN of goods from a shop that ships free from 500 PLN). The
seller's line says so. Customs duty is flagged (and left out of the total) when a seller
outside the EU sends more than EUR 150 of goods, or when no EUR rate came
to check. Delivery is the slowest line's; returns the shortest.

Kept: the cheapest (a basket on time before a late one), the fastest
(the slowest part's maximum, then price), and the fewest sellers (then
as the cheapest). A basket equal to an earlier one says `same_as`.

Rates come with the call (`rates`, units of the project's currency for
one unit of another, at most 6 decimals) with `rates_source`. A
currency with no rate stops the comparison and names NBP's table A.

## Decisions against the brief

- **The state folder** is `--state`, else `SHOPMCP_STATE`, else the
  folder shopmcp runs in, as spendmcp does. harness runs each server in
  `state/mcp/NAME`, so with harness the projects are in `state/mcp/shop`.
  The brief said "the user's data dir"; this is the same place under
  harness and needs no platform code.
- **`have` items name the need they cover** (`need`), so that a need is
  skipped by an explicit choice, never by guessing from text.
- **`shop_offer_remove`** was added: an offer recorded by mistake must be
  removable without editing the file.
- **`shop_fit` takes an optional `choose`** for a whole set; without it,
  it checks each offer against its need (set checks need one offer a
  need).
- **An offer's page recorded twice for the same need is refused**, so a
  retried call doesn't count the same offer twice.
- **Shipping once a seller** takes the highest shipping among that
  seller's lines. Shops' real rules (free above a sum, per parcel) vary;
  the agent can record the shipping a page states for the whole order.

## Not in this version

- No network: no shop is read, and nothing is checked again before a
  purchase (the skill says to).
- Customs duty is not computed; import VAT only for Poland.
- No watching for price drops or stock (planned, opt-in).
- No inventory of the household kept by shopmcp: `have` is per project,
  filled from the agent's memory.

## Tested

Unit tests (money, validation, fit, compare, the tools, the server) and
`scripts/smoke.sh` over MCP with three made-up shops, on Windows 11 and
Linux (WSL). Not run: macOS (CI's servers group runs it), a real shop's
page, a real agent running the skill.
