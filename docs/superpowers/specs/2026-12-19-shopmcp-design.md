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
tried up to 50,000, and up to 5,000,000 of work (combinations × the
needs and the pairs of needs whose offers can clash); sets that fail a
set check are left out and counted. Each set is scored without being
built: each candidate's money, seller, delivery and draw are worked out
once, the pins, power and link checks are lookups, and only the three
kept are built in full (since 2026-12-20: building every set took
2.5 GB for 40 needs). Above either cap each kind of basket is picked
need by need, and the answer says so: for each need its best offer by
the kind's measure (cost alone; delivery, then cost; a seller already in
the set, then the seller that can supply most needs) that fits with the
offers picked before it, backing up to the next-best offers when none
does, up to 100,000 offers a kind. When no set fits there is no basket,
and the note says so.

A basket's total, per seller: goods converted at the call's rate (rounded
half up, integers only); VAT of 23% for a price without VAT, delivered to
Poland (import VAT for goods from outside the EU, Polish VAT for a net
price from a shop in the EU), on the goods and on the seller's shipping;
and shipping once: the highest the seller's lines quote, or nothing when
the seller's order in the basket (its goods converted, with the VAT a
net-priced shop in the EU adds; import VAT is paid at the border) reaches
the lowest `free_shipping_over` any of its offers states (added after the
first real run on the lantern project, 2026-12-19, where a basket charged
13.99 PLN of shipping on 947.69 PLN of goods from a shop that ships free
from 500 PLN). The seller's line says so. Customs duty is flagged (and
left out of the total) when a seller outside the EU sends goods worth
more than EUR 150 without VAT (a price with VAT has Poland's 23% taken
back out; outside Poland the rate isn't known, and the flag says the
value it used is with VAT), or when no EUR rate came to check. Delivery is the slowest
line's; returns the shortest.

Kept: the cheapest (on time, then timing unknown, then late; then the
total), the fastest (the slowest part's maximum, then price), and the
fewest sellers (then as the cheapest). A basket equal to an earlier one
says `same_as`.

Rates come with the call (`rates`, units of the project's currency for
one unit of another, at most 6 decimals) with `rates_source`, for the
currencies of the candidates (none when a need has no candidate). A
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

## Guides (added 2026-12-19, later)

The owner asked for a butler that helps someone put together a set of
electronics they bought, step by step. shopmcp already knows the
project's parts, links, pins and power, so the guides live there too:
`guides/NAME.json` in the state folder, optionally tied to a project.

- **Steps**: id, title, do, why, `safety` (the hazard), `source` (an
  https address of the maker's document, or "own suggestion") and a
  check (`command` with `expect`, `photo` with `see`, or `owner`). At
  most 60 steps; strict validation as for offers.
- **A safety step's check must be `owner`** (decided here: the brief
  let any check sit on a safety step, but a safety step is done only on
  the person's word, which a command's output can't give, so the two
  would contradict). Saved otherwise, the guide is refused.
- **Marking rules in code** (`guide.mark`): a command check is done only
  with `command_output` holding `expect` (case-sensitive; any non-empty
  output when there is none), otherwise it is recorded as failed and the
  answer says the check didn't pass. A safety step can't be skipped and
  is done only with `owner_said`. A photo check takes `photo` or
  `owner_said`; an owner check takes `owner_said` or `photo`. A refused
  mark records nothing. The last five failures are kept, their text cut
  at 400 bytes; evidence at 2000; control characters become spaces.
- **Progress across saves**: a step whose id and `do` are unchanged keeps
  its progress; any other starts again.
- **The safety note**: a guide tied to a project with a power or lithium
  part (a power budget, or a need or thing it has whose words name a
  battery, cell, 18650, UPS, charger, power supply or mains) and no step
  with a safety line saves, and the answer says so.
- **No expect without a source.** An empty `expect` passes on any output,
  an error message too; shopmcp can't see exit codes (the agent passes
  only the output). The skill tells the agent to read such output and
  mark an error as failed.

### The example guide

`shopmcp/examples/lantern-guide.json`, 22 steps, 7 of them safety steps.
Read on 2026-12-19:

- Waveshare's wiki, SIM7600G-H 4G HAT (B)
  (https://www.waveshare.com/wiki/SIM7600G-H_4G_HAT_(B)): the SIM and
  earphone go in with the HAT powered off; the LTE antenna is connected
  before power-on; on boards other than the Pi Zero the HAT connects by
  micro USB; PWR on and NET flashing; minicom on /dev/ttyUSB2 at 115200;
  AT+CPIN? and AT+CSQ in its troubleshooting. `expect` "ttyUSB2" for
  `ls /dev/ttyUSB*` comes from that page. The page gives no USB ID, so
  `lsusb` isn't a step.
- Waveshare's wiki, UPS HAT (https://www.waveshare.com/wiki/UPS_HAT),
  matched to the 18306 by its description (two 18650 cells, 5 V 2.5 A,
  8.4 V 2 A charger); the product number isn't on the page: the safety
  cautions (polarity, no mixing old and new or different brands, the
  WARNING LEDs for a reversed cell, only the charger provided, charge
  once before first use), I2C on with raspi-config, the INA219.py demo
  and the sign of its current. The page doesn't give the INA219's I2C
  address, so `i2cdetect -y 1` has no `expect`.
- RAK's RAK4631 installation guide
  (https://docs.rakwireless.com/product-categories/wisblock/rak4631/installation-guide/):
  never power the module without an antenna on the IPEX connector.
  RAK's Meshtastic setup page for the RAK4631: the device connects
  through USB. RAK's starter-kit pages answered 404 at the addresses
  tried.
- Meshtastic's CLI pages (https://meshtastic.org/docs/software/python/cli/
  and its installation page): `pip3 install --upgrade "meshtastic[cli]"`,
  pipx when pip refuses, `meshtastic --info` finding the port itself.
  Meshtastic's LoRa page: the region is unset by default and the node
  doesn't transmit until it is set; EU_868 is one of the regions; the
  `--set lora.region` form comes from its example.
- Own suggestions (4 steps): power off before fitting boards,
  `i2cdetect -y 1`, `mmcli -L`, and `arecord -l && aplay -l` for the
  speakerphone. None of their outputs is in a maker's document, so none
  has an `expect`.

Not verified: no step has been done on real hardware; the parts' real
behaviour (the NET light, the ports, the region in `--info`'s output)
was not seen.
