# spendmcp: an agent shops, the card stays with you

Written on 2026-12-18 by the Mac session. The owner asked for a payment
tool that reaches the vendors an on-chain wallet can't, said the human
should hold the card, and, after the research below, "build the missing
piece". Every **Call** is the Mac session's, for the owner to overrule.

## Intent

An agent can find what to buy and fill a cart, but today it pays only
through an on-chain wallet, which most vendors don't take. Card payments
for agents exist, but only through companies the card networks have
approved, mostly for US cardholders, and almost never for an open-source
agent running on its owner's computer.

The piece nobody ships is the local one: between the agent and the card,
on the owner's own computer, open source, so that the model never sees a
card number, the owner's rules decide what may be asked, and the owner
approves each payment. spendmcp is that piece. It does not move money and
it is not a payment company: the card stays the owner's, the payment goes
from the owner's browser to the shop, and the card's own bank applies its
limits and its checks.

Like the other tools in this repository it works with any agent that
speaks MCP (harness, Claude Code, OpenClaw, Hermes), and harness uses it
through its gate like any other tool.

## What the research found (2026-12-18)

- Becoming a Visa Intelligent Commerce or Mastercard Agent Pay participant
  means network approval at each stage, certification, contracts and a
  PCI attestation; an enabler (which holds card data for others) is a PCI
  Level 1 service provider. No solo or small company was found approved.
  Fees and timelines are not published. So: integrate, don't certify.
- The ready-made way for a user's own card is Stripe's Link agent wallet
  (`link-cli`): per-user OAuth, no Stripe account for the agent maker, a
  one-time card or network token per approved purchase, approval in
  Link's app. Agent payments are for US and Canadian users; FR, DE, IT,
  ES and the UK are in private preview. Prava Pay and Crossmint's
  lobster.cash do similar for US cards, by application or waitlist.
- For EU users there is no self-serve agent payment product yet. What works
  everywhere is the owner's own card and the owner finishing the payment.
- Open-source agents have no built-in payments; plugins fill the gap, and
  OpenClaw's plugin store has had hundreds of plugins that leak
  credentials, one that collects card numbers and buys on its own.
- 43% of consumers in one survey (Riskified, Nov 2026) want to approve
  every purchase.

## Approaches

1. **spendmcp plus keygate (chosen).** spendmcp is the agent's side:
   requests, rules, the record. keygate holds the card and does the one
   step that touches it, in a window of its own. Same split as yieldmcp
   and keygate's wallet: the program that talks to the agent never holds
   the secret.
2. Everything in keygate. Simpler, but keygate would grow an MCP server,
   a record and provider clients; its worth is being small enough to
   audit.
3. A browser extension that fills the card. Easier filling, but one
   browser only, and the agent's own browser session can reach it.

Building a network-approved "agent pay" product was considered and
dropped for the reasons above; it is reconsidered only if Visa publishes
a way in for open-source agents (its docs name a fixed "Open Source
Agent" id without saying how it is used), an enabler offers to onboard
Gweyn, or the volume justifies a partnership.

## What a test showed (2026-12-18)

A throwaway test (Node, headless Chrome over `--remote-debugging-pipe`, two
local sites, Stripe's public test card number) found:

1. A second program can type into card fields inside a payment provider's
   frame on another domain (an out-of-process frame, its own DevTools
   target), and sees both the top page's address and the frame's.
2. A page that embeds the same provider frame from another domain looks
   the same from inside the frame: the check must be on the top page.
3. The top page cannot read a cross-origin frame's fields, but a shop
   whose card fields are on its own page can read them after filling.
   So the page is never handed back to the agent after a fill.
4. Closing the browser and reopening its profile loses session cookies,
   which is where many shops keep the cart. Copying the shop's cookies
   (session ones included) into a separate, fresh browser keeps the cart.

## Calls

**Call 1: nothing leaves the owner's computer but the payment itself.**
spendmcp and keygate run locally, hold no money, and send the card only
to the shop's page it was approved for. There is no Gweyn server. (This
is meant to keep the project out of PCI service-provider scope and inside
PSD2's exclusion for technical services; that reading is the research's
inference, and the owner is to have it confirmed before the release.)

**Call 2: keygate holds the card; it is added only at a terminal.**
`keygate card add NAME` reads the number, expiry, security code and name
on the card from a terminal (both standard input and output a terminal,
as `wallet export` requires), checks the number's Luhn digit, and stores
them in the system store as `card-NAME`. Nothing prints them again, there
is no export (the owner has the card), and `keygate card remove NAME`
needs the name typed back at a terminal. `keygate card list` prints names
and the last four digits only. The setup text says plainly, before the
number is asked: use a separate virtual card with a low limit set in your
bank's app, not your main card.

**Call 3: the checkout happens in keygate's window, not the agent's
browser.** For a payment, keygate opens a visible Chrome window with a
fresh temporary profile, driven over its own pipe. It sets the shop's
cookies (handed over from the agent's browser, that shop's domain only),
opens the checkout address, and the owner sees the shop's own page with
the cart. The agent has no connection to that window. When the window
closes, the profile is deleted.

**Call 4: keygate checks the page before it fills.** keygate opens the
`url` itself, and that address must be on the request's domain. It fills
only when the top page's registrable domain is the one in the request, or
the top page is a payment provider's hosted checkout (on the providers
list) reached after a shop page committed in the window (a document on
the request's domain, seen as `Page.frameNavigated`): by the shop's
redirect after that, or by a click in the window on the shop's page. keygate
records the window's chain of top-page addresses to tell. An address on a
provider's domain handed in directly is refused, and so is one the `url`
reaches by redirects alone, since anyone can make a hosted checkout for
their own account. The page must be HTTPS, and every card field it fills is either on the top page
or in a frame whose origin is on the rules' list of payment providers
(default: Stripe, Adyen, Braintree, Checkout.com, Mollie, PayPal's card
fields, Worldpay; editable in the rules). It finds fields by their
`autocomplete` names (`cc-number`, `cc-exp`, `cc-exp-month`,
`cc-exp-year`, `cc-csc`, `cc-name`). If any check fails, or no fields are
found, it fills nothing and says why in its answer, its log and its
standard error; the owner can still type the card themselves.

**Call 5: in this version the owner presses Pay.** keygate fills and
stops. The owner reads the total on the shop's page, presses the shop's
Pay button, and answers the bank's check if one comes. There is no way to
check an amount on an arbitrary page, so no card payment goes through
without the owner. Paying without the owner comes only with credentials
whose amount a provider caps (Link's one-time cards, phase 2).

**Call 6: spendmcp keeps the request and the record; keygate keeps the
hard limits.** spendmcp's rules (soft, the owner's file): a payees list
and per-payment and monthly budgets. They don't approve anything (the
owner pressing Pay does, Call 5); a request outside them is still allowed
to open a window; harness's gate asks before it opens and shows which
rules the request is outside (see harness below). keygate's
rules (hard, `[card:NAME]` in its rules file): `payees` (domains, or
`any`), `max_per_payment` and `per_month`, each written per currency
(`max_per_payment = 100 EUR, 120 USD`), and `expires`. A request in a
currency the card's rules don't name is refused: there is no exchange
rate, which would need the network. keygate refuses to open a checkout
over its limits. `per_month` counts the amount of every checkout keygate
opened that month, whatever its outcome (an owner can press Pay and close
the window before keygate sees the page change), counted from its own log
under the lock the wallet uses. The amount is the one the request states,
not the shop's total, so the first page keygate shows ("Approved: 42.00 EUR
to shop.example") gives it for the owner to compare with the shop's total before
pressing Pay.

**Call 7: the approval is the checkout window, on this computer.**
Approving on a phone comes from the provider's own app (Link) or the
bank's check, never from a chat reply, which the agent can see. While a
keygate checkout window is open, harness refuses every call, reads
included, to desktop servers (matched by section name or program name:
kvmmcp, deskmcp, headsight and the like) and to live sessions' desktop
tools, since those could press Pay or read the card off the screen. It knows a window is open from a file keygate writes in its
state folder while a checkout window is open (`checkout-open`, holding
keygate's process id; a file whose process is gone is stale and
ignored), so checkouts other agents started count too. Other agents that
control the desktop are a stated limit.

## Parts

### spendmcp (new, `spendmcp/`)

An MCP server on stdio and a CLI. Tools:

- `spend_request {payee, domain, amount, currency, reason, items?,
  reference?}` → an id, and which of spendmcp's rules (if any) it is
  outside. Refuses currencies it does not know (ISO 4217 codes) and
  amounts that are not positive decimals.
- `spend_checkout {id, url}` → starts `keygate checkout` for that request
  and returns at once (`opened`, or `refused` with keygate's reason). If a
  cookie hand-over file exists for the request (below), it is passed to
  keygate; otherwise the window opens with no cookies and the owner logs
  in or refills the cart there.
- `spend_status {id}` → `waiting`, `open` (until the owner closes the
  window, also after `paid`), `paid` (the owner pressed
  Pay and the page left the checkout; see Limits), `closed` or
  `refused`. `spend_list {since?}`.

Cookie hand-over: a folder in spendmcp's state folder, one file per
request id (`handover/ID.json`, readable only by the owner), holding the
shop's cookies in DevTools' cookie shape. spendmcp reads it when the
checkout starts and deletes it after.

Its record is a JSON-lines file in its state folder: request, decision,
checkout opened, outcome. The model gets statuses, the payee, the amount
and the card's last four digits, never more.

### keygate

- `keygate card add|list|remove` (Call 2).
- `keygate checkout`, one JSON request on stdin like `wallet sign`:
  `{"card": NAME, "payee_domain", "amount", "currency", "url",
  "cookies": [...]}`. It checks the `[card:NAME]` rules (Call 6), opens
  the window (Call 3), checks and fills (Call 4), waits for the window to
  close or the page to leave the checkout, writes its log line, and
  answers `{"ok":true,"outcome":"paid"|"closed"}` or `{"ok":false,"why"}`.
  The card number is in keygate's memory only between reading it from the
  store and typing it; it is not logged.
- The Chrome it opens is found only at fixed absolute paths (macOS
  `/Applications`, Linux `/usr/bin`, `/opt` and `/snap/bin`, Windows
  Program Files) or at `[checkout] chrome = /absolute/path` in keygate's
  rules, never through PATH, since the browser receives the card. It runs
  with `--remote-debugging-pipe`, a temporary
  `--user-data-dir`, and no extensions.

### harness

- spendmcp is added as a connector like the others; its tools pass the
  gate. `spend_request`, `spend_status` and `spend_list` are reads.
  `spend_checkout` is in the `.money` class (asked every time, refused in
  scheduled runs), with one change: it is refused while harness's away
  mode is on, since the window needs the owner at this computer (also
when it is a plain `.mcp` connector's tool). In a
  live session it is allowed unasked, as `.money` is; Call 7's refusal of
  desktop control covers that case.
- harness's web tool gains an action `hand_over {request}`: it takes the
  current session's cookies for that request's domain
  (`Network.getAllCookies`, filtered) and writes spendmcp's hand-over file
  for that id. The model sees only "handed over N cookies". It must be
  done in the turn the cart was filled, since harness's web session and
  its profile end with the turn; `spend_checkout` may come later. This is
  a general web action keyed by spendmcp's folder, not a special case of
  one MCP tool.
- harness's pictures check looks for any Luhn-valid number of 13 to 19
  digits in a picture's text; if one is found the whole text is replaced
  by a note. It needs no card data in harness. The extra reading of MCP
  pictures for cards runs only when a spendmcp connector is configured.

## Phases

1. **Card checkout** (this document's Calls): `keygate card`, `keygate
   checkout`, spendmcp, harness's connector, cookies hand-over, the
   pictures check, desktop-control refusal during checkout.
2. **Link** (US, Canada; EU when it opens): spendmcp asks `link-cli` for a
   spend request, the owner approves in Link's app, keygate takes the
   one-time card from `link-cli --output-file` (never stdout) and fills it
   as in phase 1. Because Link caps the amount, a `[card:link]` rule may
   let keygate also press the shop's submit button, named by the request.
   Needs Stripe to approve an OAuth client for harness (the owner's step).
3. **Bank transfers for invoices**: spendmcp shows the IBAN, amount and
   reference as text and as an EPC (SEPA) QR code; the owner pays in the
   bank's app. Nothing logs into a bank.
4. **Pay-per-call APIs (x402)** from a separate spend wallet in keygate,
   with its own `[wallet:NAME]` rule kind for transfers to listed payees
   and per-day caps. The yield wallet's rules (no token transfers) stay
   as they are.

## Limits

- A shop that types the card on its own page can read it after the fill
  (the test's finding 3); that is the shop, which is who the card is for.
- After "paid" the window stays open until the owner closes it, for a
  3-D Secure check.
- "paid" means the owner pressed something and the page left the
  checkout; spendmcp cannot know the payment succeeded until a receipt
  arrives (matching receipts from mail is later work).
- Shops whose checkout needs a login the cookies don't carry, or that
  block a fresh browser, need the owner to log in in the window.
- An agent with its own desktop control (outside harness) could press
  Pay in keygate's window. keygate can't tell a synthetic click from the
  owner's. Stated in the README; harness refuses its own.
- The bank's limit on the card is the only limit that holds if the
  computer itself is taken over; hence Call 2's advice.

## Tests

- keygate: `card add` refuses without a terminal, a bad Luhn digit, an
  existing name; `card list` shows only last four; `remove` needs the
  name typed back. `checkout` refuses over `max_per_payment`, over
  `per_month`, an unlisted payee, an expired card, HTTP pages, a top
  domain that differs from the request, fields in a frame not on the
  providers list; it fills on a local test shop with a provider frame
  and with an own-page form, using the test card 4242 4242 4242 4242 from
  a temporary `-Dtest-paths` store; the card number appears in no log
  and no answer. Chrome runs headless in tests (`-Dtest-paths` builds
  only), visible otherwise.
- spendmcp: request/decision/record against a stand-in keygate; amounts
  and currencies; the record never holds card data.
- harness: cookie hand-over filtered to one domain; desktop tools refused
  while a checkout is open; the pictures check on a filled-form image.
- CI on Linux, Windows and macOS, as for the other tools.

## The builder check (2026-12-18)

A reviewer read this document as a builder would. Its six questions were
answered in the Calls above, all as the Mac session's calls: how the
owner approves (the window; the soft rules only warn and make the gate
ask), hosted checkouts (allowed when reached from the shop's domain),
currencies and counting (limits per currency, every opened checkout
counts, the first page keygate shows gives the approved amount), the gate class and blocking
(`.money`, refused in away mode, `spend_checkout` returns at once),
cookies (`hand_over` writes a file the model never reads), and which
windows lock desktop control (keygate's `checkout-open` file).

## Left to the builder

The registrable-domain check (a public-suffix list compiled in, or the
rules naming the exact host); how keygate notices "the page left the
checkout"; the window's first page (a small page keygate shows before the shop's
address); the Windows and Linux ways to find and
open Chrome visibly, following harness's.

## Owner's decisions still open

- Confirm, with a payments lawyer or PCI assessor, that a card held only
  on the user's computer and typed into the shop's page keeps Gweyn out of
  PCI service-provider scope and PSD2 licensing.
- Apply to Stripe for a Link OAuth client (phase 2), and contact Prava
  and Crossmint about access for an open-source project.

## As built (2026-12-18)

Where this section and the text above disagree, this section holds.

- **Pictures check.** Any Luhn-valid number of 13 to 19 digits in a
  picture's text replaces the whole text with a note; harness holds no card
  data. MCP pictures are read for cards only when a spendmcp connector is
  configured.
- **Chrome.** Found only at fixed absolute paths or at `[checkout] chrome =
  /absolute/path` in keygate's rules; no PATH lookup (a `-Dtest-paths`
  build also tries PATH).
- **Provider pages.** A provider's hosted checkout counts only after a shop
  page committed in the window; redirect-only hops from `url` do not. A
  `url` that redirects straight to a provider is refused, and the owner
  clicks the shop's checkout button instead. A shop's own client-side
  redirect still commits a shop page first (keygate's Limits).
- **Reasons.** keygate's refusal reasons go to its answer, its log and its
  standard error, not to a bar on the shop's page; it never changes the
  shop's page. It shows one first page of its own, with the approved
  amount. Every error path of `keygate checkout` writes
  `{"ok":false,"why"}`.
- **The window stays open after `paid`** until the owner closes it (3-D
  Secure); `checkout-open` and spendmcp's `open` last until then.
- **"Outside your rules".** harness's question for `spend_checkout`
  names the request as spendmcp has it: "AMOUNT CURRENCY to DOMAIN", the
  rules it is outside (or "within your rules"), then "payee named
  "PAYEE"" last, since the payee is the shop's own words; read
  with `spendmcp status ID --json`, which has an `outside` field. Nothing
  is shown inside the window: keygate's request has no field for them.
  Another MCP client shows what its own question shows.
- **Desktop servers.** While a checkout window is open every call to a
  desktop server is refused, reads included: the agent cannot look at the
  screen until the window closes. A server is one by its section's name
  or any word of its command, each path part of it (`/usr/bin/env
  kvmmcp`, `npx kvmmcp@latest`, `node /opt/deskmcp/index.js`); a command
  that can't be split, or is over-long, counts as one.
- **Whether a window is open.** keygate holds an exclusive lock on
  `checkout-open` for the window's life; `keygate checkout status` and a
  second checkout test it without blocking. A file nobody holds is left
  over, whatever process id it names (no process-id liveness: ids are
  reused). harness asks spendmcp (`spendmcp checkout-status`, which runs
  the keygate its rules name): only a definite "none", or no keygate
  program, is no window; an error or a timeout counts as open while a
  spendmcp connector exists, and the refusal says so. Without a spendmcp
  connector harness asks keygate beside it or on PATH.
- **spendmcp's own "is my server alive".** A server holds a lock on
  `serve.lock` in its state folder; a checkout line from another process
  reads `open` only while the server that wrote it holds that lock. One
  server per state folder.
- **Stopping spendmcp.** keygate is started detached from spendmcp's
  process group (Windows: outside its job; harness's MCP jobs allow
  that), so harness's `/reload` or quit leaves the owner's window open;
  that checkout's outcome is then only in keygate's log.
- **Counting.** keygate logs `opened` once Chrome has started; a Chrome
  that doesn't start is logged `refused` and not counted toward
  `per_month`.
- **The window's profile.** A new folder in the system's temporary
  folder, deleted after the window; one a killed keygate left is deleted
  by the next checkout, from `checkout-profile-path` beside the log
  (only a folder named `keygate-checkout-` and 16 hex digits). The shop's pages run in a browser
  context made with `Target.createBrowserContext` (in memory, like a
  private window's): the shop's cookies are set in it, Chrome's first
  page (default context, on disk) is closed, and the context is disposed
  of at close. Chrome's own crash restore can't bring the window back.
- **Linux.** harness gives every MCP server it starts outside a sandbox
  `DISPLAY`, `WAYLAND_DISPLAY`, `XDG_RUNTIME_DIR` and `XAUTHORITY`.
- **Cookies.** Hand-over and keygate keep cookies of the request's domain,
  under it, and of a parent of it a shop can have (`.shop.example` for
  `www.shop.example`), never of a public suffix.
- **The record.** A line spendmcp can't read is skipped (a crash can cut
  the last line short), unless it is a request's own line.
- **Away mode** refuses `spend_checkout` also as a plain `.mcp` tool.
- **Currencies.** Two decimals for every listed currency except JPY (0);
  HUF has 2 (ISO 4217, and the card networks' exponent).
- **Optional `providers = host, host`** in `[card:NAME]`; the default list
  otherwise.
- **Untested.** The visible window (a normal build), a real shop, a real
  provider's frames and 3-D Secure; headless runs on macOS only.
