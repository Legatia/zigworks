# shopmcp

Planning a purchase for a purpose, for an AI agent, over MCP on stdio.
The agent writes down what a project needs, part by part, with the facts
each part must have and the parts that must match (an antenna's
connector and its radio's). It records offers it found on shops' pages.
shopmcp then checks whether the parts work together and compares whole
baskets as delivered: shipping once a seller, VAT for prices without it,
a flag where customs duty may apply.
It answers the cheapest basket, the fastest, and the one from the fewest
sellers.

```
agent ──MCP, stdio──▶ shopmcp ──▶ projects/NAME.json in its folder
  │
  └── browse / fetch / web (harness's own tools) ──▶ shops' pages
```

shopmcp reaches no network: the agent finds the offers and records
each one. It buys nothing, pays nothing and opens no shop. Buying stays
with the owner, through spendmcp and keygate's checkout window, where
the owner presses Pay.

macOS, Linux and Windows. One binary, nothing beyond the Zig standard
library (and libc on macOS).

**State: 0.1.0, written on 2026-12-19 and tested with its own unit tests
and `scripts/smoke.sh` (made-up shops) on Windows 11 and Linux (WSL). No
real shop page has been read through it, and no agent has run the
plan-a-build skill yet.**

## The tools

| Tool | What it does | Reads only |
|---|---|---|
| `shop_project_save` | Saves a project's plan: its purpose, the needs (with `requires`, `links` and `qty`), what the household has (`have`, which covers a need), `limits.power_budget_w`, the currency (PLN) and the country (PL). A plan saved again keeps the offers of the needs that stay. | no |
| `shop_project_show` | A project's plan and its offers. | yes |
| `shop_project_list` | The projects: name, purpose, how many needs and offers (it counts the offers without reading them). | yes |
| `shop_offer_add` | One offer for a need, from a shop's page: seller, domain, title, page address, the price of one piece, currency, VAT included or not, shipping, the order value from which the seller ships free (`free_shipping_over`), the country it ships from, delivery days, returns, stock, and the part's facts (`spec`). An offer seen on a price comparison site keeps the selling shop as `seller` and `domain`, with the site in `listed_on` (`ceneo.pl`): its `url` may then be the site's page. | no |
| `shop_offer_remove` | Removes an offer by its id (`o3`). | no |
| `shop_fit` | Each offer against what its need requires; with `choose` (`{need: offer}`), a whole set: pins used twice, the power budget, and the facts linked parts must share. | yes |
| `shop_compare` | The baskets: one offer a need, sets that don't fit left out, totals in the project's currency. Rates for other currencies come with the call (`rates`, `rates_source`), for the currencies of the offers it prices. | yes |

### Facts and checks

A part's facts are `{"key": value}`: text, a number, true or false, or a
list (a board's pins). A need's `requires` uses the same keys:

- a list means one of these: `"band": ["B3", "B20"]`;
- `"<=5"`, `">=3"`, `"<5"`, `">3"` mean a number on that side (a plain
  number after the sign: `"<=5W"` is refused when the plan is saved);
- anything else means the same value (text without regard to case; a
  part whose fact is a list passes when the list holds it).

Each check passes, fails, or is **unconfirmed** when the part's page
doesn't state the fact, or a number is wanted and the page's text has
none to read ("5V"). Unconfirmed is never a pass: the answers list
those checks so the owner knows what to look up.

`pins` lists the pins a part uses alone (a UART, a chip select, a reset
line). Leave out shared buses such as I2C's SDA and SCL: two parts that
list the same pin fail the set. `power_w` adds up against
`limits.power_budget_w`; a part with no `power_w` makes that check
unconfirmed unless the stated ones already go over. A link
`{"to": "lte_antenna", "via": "connector"}` passes when both parts state
the same `connector` (either may list what it comes with: `"SMA"` and
`["SMA", "RP-SMA"]`); it is unconfirmed when one doesn't state it, or
when one states a number and the other text no number reads from (5 and
`"5V"`).

### Prices

All money is whole minor units (grosze, cents), never a float. A price is
one piece's, as text written as on the page with a dot (`"129.99"`). Currencies:
EUR, USD, GBP, PLN, CHF, CZK, SEK, NOK, DKK, HUF, RON, BGN, JPY, CAD, AUD,
CNY.

A basket's total is, for each seller: the goods (price × quantity,
converted at the given rate and rounded half up), VAT at 23% for a price
without VAT, on the goods and on the seller's shipping: import VAT for
goods from outside the EU, Polish VAT for a net price from a shop in the
EU (only for delivery to Poland; elsewhere the seller's `vat_note` says
it isn't added), and shipping once:
the highest a seller's lines quote, or nothing when the seller's order
in the basket (its goods converted, with the VAT a net-priced shop in
the EU adds; import VAT is paid at the border) reaches
the lowest `free_shipping_over` any of its offers states; the seller's
line says which ("free above 500.00 PLN", or "...; this order is under
it"). A threshold in another currency is converted at the same rate.
Customs duty is only flagged, when a seller outside the EU sends goods
worth more than EUR 150 without VAT (a price with VAT has Poland's 23%
taken back out; for a project delivered elsewhere the flag says the
value is with VAT, since the rate there isn't known), or when no EUR
rate was given to check. Delivery is the slowest part's; `need_by` (or
the project's `deadline`) marks a basket that would arrive late, and the
cheapest prefers one on time, then one whose timing isn't known
(`on_time: unknown`), then a late one.

Up to 50,000 combinations are tried one by one, each scored without
building it; only the three kept are built in full. The work counts too:
combinations × (needs + pairs of needs whose offers can clash on pins or
a linked fact), at most 5,000,000. Above either, each basket is picked
need by need and the answer says so, as a cheaper or faster set may
exist: for each need, in order, its best offer by the kind's measure
(cost alone: price × quantity, VAT and shipping; delivery, then cost; a
seller already in the set, then the seller that can supply most needs,
then cost) that fits with the offers picked before it. When none fits,
the next-best offers of the needs before it are tried, up to 100,000
offers a kind. When no set fits, under the cap or above it, there is no
basket and the note says so.

## Guides

A guide takes a person through putting the parts together, one step at
a time, optionally for a project. Each step has what to do, why, a
`safety` line when it guards against a hazard, its `source` (the https
address of the maker's document, or "own suggestion"), and a check:

- `command`: a command for the agent to run on the machine the parts are
  on (shopmcp runs nothing), with `expect`, text its output must contain
  (case-sensitive), or none;
- `photo`: what a photo should show;
- `owner`: what the person confirms.

| Tool | What it does | Reads only |
|---|---|---|
| `guide_save` | Saves a guide (`name`, `project`, `title`, `level` short or explain, `steps`, at most 60). A step with a `safety` line must have an `owner` check. Saving again keeps the progress of steps whose id, `do`, `safety` and check are unchanged, and starts the others again. A guide for a project with a power or lithium part and no safety step saves, with a note saying so. | no |
| `guide_show` | The guide with every step's progress. | yes |
| `guide_list` | The guides, and how many steps of each are done. | yes |
| `guide_next` | The first step not done, with its check, its failed attempts, and "n of m done"; when all are done, it says so. | yes |
| `guide_mark` | Marks a step done, failed or skipped, with evidence (`command_output`, `owner_said` or `photo`, and its text). | no |
| `guide_reset` | Starts a step again, or the whole guide. | no |

The rules are in code:

- a command check is done only with `command_output` evidence holding
  `expect` (any output when there is none); anything else is recorded as
  a failed attempt, and the answer says the check didn't pass;
- a step with a `safety` line can't be skipped, its check is the
  person's word, and it is done only with `owner_said` evidence;
- a photo check takes `photo` evidence (the agent's description of the
  picture) or `owner_said`;
- the last five failed attempts are kept for troubleshooting;
- evidence and notes are data: control characters become spaces, and
  they are cut at 2000 bytes (400 in the failure history).

A check with no `expect` passes on any output, an error message too: the
skill tells the agent to read the output and mark an error as failed.

`examples/lantern-guide.json` is an example guide for the lantern parts
(Waveshare's SIM7600G-H 4G HAT (B) and UPS HAT with two 18650 cells,
RAK's WisBlock Meshtastic kit over USB, a USB speakerphone) on a
Raspberry Pi 4, with each step's source from Waveshare's wiki, RAK's
documentation or Meshtastic's, or marked own suggestion.

## Quick start

```
zig build
./zig-out/bin/shopmcp --state /tmp/shop call shop_project_save "$(cat examples/lantern.json)"
./zig-out/bin/shopmcp --state /tmp/shop call shop_project_show '{"name":"lantern-proto"}'
```

`examples/lantern.json` is an example plan: a tabletop assistant box on
a Raspberry Pi 4 with a 4G HAT, an 868 MHz LoRa radio for Meshtastic, a
UPS HAT and a speakerphone. Its requirements are a starting point to
check against datasheets; it holds no prices.

```
usage: shopmcp [--state DIR] [serve]          MCP on stdio (the default)
       shopmcp [--state DIR] call TOOL JSON   one tool call; prints the answer text; exit 1 when it is an error
       shopmcp tools                          the tools/list answer
       shopmcp version
```

Projects are kept in `DIR/projects/NAME.json` and guides in
`DIR/guides/NAME.json`. `DIR` is `--state`, else `SHOPMCP_STATE`, else
the folder shopmcp runs in. Each file is written whole (a new file,
renamed over the old), and the tools that change a file take turns on
`DIR/shop.lock`, so two agents adding offers at once both land.
`SHOPMCP_TODAY=YYYY-MM-DD` fixes today's date, for tests; otherwise the
date is read at each call. A request line is at most 2 MiB; a longer
one is answered with an error and skipped.

## With harness

Build it and put it on your PATH. In harness's mcp.ini
(`harness/mcp.ini` here has the section with notes):

    [shop]
    command = shopmcp serve
    reads = hints

Keep the name `shop`: the skills call the tools by it. `reads = hints`
lets the seven tools that only read (the project's show, list, fit and
compare, the guide's show, list and next) run without a question in runs
you watch; the six that write (save, offer add and remove, guide save,
mark and reset) ask as any write does. harness runs it in
`state/mcp/shop` in the data folder, where the projects are kept.

Loading one of the skills marks the run as outside text (an installed
skill does), and so does an answer from shopmcp, which holds what shops'
pages said: after that the reads ask too, as planmcp's do. In a run
driven through harness on 2026-12-19 that was four extra questions in
one build (show the project, next step twice, show the guide). To let
the reads run unasked in your own runs only, add to rules:

    [owner]
    allow mcp shop/shop_project_show *
    allow mcp shop/shop_project_list *
    allow mcp shop/shop_fit *
    allow mcp shop/shop_compare *
    allow mcp shop/guide_show *
    allow mcp shop/guide_list *
    allow mcp shop/guide_next *
    [all]

and send /reload. Leave the writes asked: they record what a page said
and what a step's check showed.

**Do not set `own = yes` for shopmcp.** The offers in its answers are
copied from shops' pages: other people's text.

The skills: `harness skill add /path/to/shopmcp/skills` installs
`plan-a-build` and `guide-a-build`. `guide-a-build` starts from the
project (or what the person has, or a photo), reads the makers'
documents before writing a step, puts the safety steps first, writes no
steps for mains wiring or for charging or repairing lithium cells, and
then goes one step at a time: the agent runs each command check with
`shell` (the gate asks) on the machine the parts are on, and marks it
with the output. `plan-a-build` asks what the build is for, writes the needs, looks
for offers on Polish shops' pages first (a comparison site for the
range, then the shops), records them, gets exchange rates from the
Polish central bank's table A, checks the fit, compares the baskets and
shows two or three. Then it stops. It buys only when the owner says so,
seller by seller, through spendmcp's `spend_request` and
`spend_checkout`.

In Claude Code: `claude mcp add shop -- shopmcp serve`.

## What it doesn't do

- Read shops' pages, search, or follow links: the agent does that with
  its own tools, and shopmcp keeps what it records.
- Know any shop's prices, stock or delivery, or check them again:
  everything is as recorded. Check a page again before buying, on the
  shop's own site when the offer was seen on a comparison site.
- Compute customs duty, or import VAT for a country other than Poland.
- Buy, pay, or hold a card.

## Building and testing

Zig 0.17.1:

```
zig build test --summary all   # unit tests, then scripts/smoke.sh (needs python3)
```

The smoke script runs the binary on the command line and over MCP in a
temporary folder: a project, offers from three made-up shops (one in
Poland, one in Germany, one in China), the refusals, the fit checks and
the baskets.

## License

MIT (LICENSE).
