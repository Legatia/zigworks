# spendmcp phase 1 (card checkout) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** An agent fills a cart; keygate opens its own checkout window, checks the page and fills the owner's card; the owner presses Pay. The model never sees the card.

**Architecture:** keygate gains a card store, `[card:NAME]` rules and `keygate checkout`, which drives a visible Chrome over its own pipe. A new MCP server, spendmcp, keeps requests, the record and cookie hand-over files, and starts `keygate checkout`. harness adds spendmcp as a connector, a web `hand_over` action, a gate refusal in away mode and during an open checkout, and a card-number check on pictures.

**Tech Stack:** Zig 0.17.1 (`~/.local/zig/zig-aarch64-macos-0.17.1/zig`), Chrome DevTools protocol over `--remote-debugging-pipe`, MCP on stdio. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-12-18-spendmcp-design.md` (phase 1 only). Read it before any task.

## Global Constraints

- Nothing but the zig standard library; spendmcp's build has no dependency on keygate (it runs the `keygate` program).
- The card number, expiry, security code and cookie values never appear in a log line, an answer, an error message, or anything the model receives. spendmcp's and keygate's answers name the card by `NAME` and last four digits only.
- Tests never touch the owner's real store, rules, log, browser profile or Keychain: `-Dtest-paths` builds with `KEYGATE_STORE`, `KEYGATE_RULES`, `KEYGATE_LOG` in temp dirs; temp `HARNESS_HOME`/state dirs; Chrome only with a temp `--user-data-dir`.
- The only card number in any test or fixture is Stripe's public test number `4242424242424242` (and Luhn-invalid variants of it).
- Test pages are served on 127.0.0.1/localhost only. In `-Dtest-paths` builds keygate accepts `http://127.0.0.1` and `http://localhost` pages as if HTTPS and may run Chrome headless (`KEYGATE_CHECKOUT_HEADLESS=1`); a normal build accepts HTTPS only and always runs Chrome visible.
- Copy rules (owner's CLAUDE.md): plain labels, no slogans; risk text shown inline before acting (Call 2's "use a separate virtual card with a low limit" before the number is asked).
- No home-directory paths, personal names or emails in repo files. Commit trailer as in the session's attribution lines.
- Don't edit `desk-app/src/windows/desk.c`, `desk-app/src/linux/desk.c`, `desk-app/scripts/smoke-other.sh`, `paymcp/`, or in-app text in `desk-app/src/pages.zig`.
- Build lock: heavy builds through the scratchpad's `lockrun.sh`; check free disk (`df -h /`) first; leave `~/.cache/zig` alone.
- Every keygate command that changes the store or reads the card takes the wallets' lock (`lockWallets` in `keygate/src/wallets.zig`) as `wallet new` does.

## Review Focus

1. A request domain that is an IP address, `localhost` (in a normal build), a single label, or a public suffix (`com`, `co.uk`, `com.pl`) — refused before any window opens.
2. Amounts `0`, `-5`, `1e3`, `12.345` for EUR, `99999999999999999999`, `" 5"`, `5,00` — refused; `42`, `42.5`, `42.50` accepted and compared exactly in minor units.
3. A checkout page that, after the fill, navigates to a third domain (or the agent's `url` on the shop redirects to a non-provider domain) — no fill there, and no second fill anywhere in the same window.
4. Chrome missing, Chrome exiting at once, or the owner closing the window before any fill — answer `closed`/`refused` with a reason, temp profile deleted, `checkout-open` removed, log line written.
5. A second `keygate checkout` while one window is open — refused ("a checkout window is already open").

---

### Task 1: keygate cards: store, rules, `card add|list|remove`

**Files:**
- Create: `keygate/src/cards.zig`
- Modify: `keygate/src/rules.zig` (a `Card` struct and `[card:NAME]` sections; `card-` store names reserved as `wallet-` is), `keygate/src/main.zig` (`card` command), `keygate/scripts/smoke.sh`, `keygate/README.md` (a "Cards" section)

**Interfaces:**
- Produces (rules.zig):
  - `pub const Money = struct { currency: [3]u8, minor: u64 }` and `pub fn parseAmount(text: []const u8, currency: [3]u8) ?u64` — decimal string to minor units; currencies with 0 decimals: JPY, KRW, HUF... take the ISO 4217 exponent from a compiled table of the currencies spendmcp also accepts (EUR, USD, GBP, PLN, CHF, CZK, SEK, NOK, DKK, HUF, RON, BGN, JPY, CAD, AUD); more fractional digits than the exponent → null.
  - `pub const Card = struct { name: []const u8, payees: ?[]const []const u8 (null: any), max_per_payment: []const Money, per_month: []const Money, expires: ?i64 = null }`; `Rules.cards: []const Card`.
  - Rules lines: `payees = shop.example, other.example` or `any` (required); `max_per_payment = 100 EUR, 120 USD` (required); `per_month = 300 EUR, 360 USD` (required; every currency in one must be in the other); `expires = 2027-06-30` (parseTime).
  - `pub fn cardStoreName(buf: *[64]u8, name: []const u8) []const u8` → `card-NAME`; `isCardStoreName`. API-key sections and `add`/`rm` refuse `card-` names, as for `wallet-`.
- Produces (cards.zig):
  - `pub const Stored = struct { number: []u8, exp_month: u8, exp_year: u16, csc: []u8, holder: []u8 }` (wiped by `wipe(*Stored)`); kept in the store as JSON `{"number","exp_month","exp_year","csc","name"}`.
  - `pub fn luhnOk(digits: []const u8) bool` (13–19 digits only).
  - `pub fn add(ctx: wallets.Ctx, name: []const u8, s: Stored) !enum { added, exists }`, `pub fn load(ctx, name) !?Stored`, `pub fn lastFour(ctx, name) !?[4]u8`, `pub fn removeAsked(ctx, a, name, typed) !wallets.Asked` (typed must equal the name), each logging `{"time","card":NAME,"action":"add"|"remove"}`.
- Consumes: `wallets.Ctx`, `Store.add` (create-only), `terminal.interactive`, `confirm` in main.zig.

- [ ] **Step 1: Write failing unit tests** in `rules.zig` and `cards.zig`: `test "card sections parse with per-currency limits"` (the example above → 2 Money each, payees list), `test "a card section without max_per_payment, or with a currency only in per_month, is an error"`, `test "parseAmount"` (table of Review Focus 2, EUR and JPY), `test "luhn"` (`4242424242424242` ok, `4242424242424241` not, 12 digits not), `test "a card is stored once and comes back whole"` (dir store in a temp dir; second add → `.exists`; `lastFour` = "4242"), `test "card- names are refused for API keys"`.
- [ ] **Step 2:** `cd keygate && zig build unit -Dtest-paths` → the new tests fail (undefined).
- [ ] **Step 3: Implement** the interfaces above. `keygate card add NAME`: only when `terminal.interactive`; prints first, before any prompt: "Use a separate virtual card with a low limit set in your bank's app, not your main card. keygate types it only into the shop's own checkout page, after you approve." Then reads number (spaces allowed, stripped), expiry `MM/YY`, security code (3–4 digits), name on card, each with echo off where `tty.zig` can (add `pub fn readHidden`), checks Luhn and expiry not past. `card list` prints `NAME  ****4242` lines. `card remove NAME` at a terminal, name typed back.
- [ ] **Step 4:** `zig build unit -Dtest-paths` passes. Add smoke checks: `card add` through a pipe refuses with "runs only at a terminal"; `card list` on an empty store prints nothing and exits 0; `rm card-x` refused. Run `zig build test -Dtest-paths` → passes.
- [ ] **Step 5: Commit** `keygate: cards in the store, [card:NAME] rules, card add/list/remove`.

### Task 2: keygate checkout checks (pure)

**Files:**
- Create: `keygate/src/checkout/check.zig`

**Interfaces:**
- Produces:
  - `pub const default_providers = [_][]const u8{ "js.stripe.com", "checkout.stripe.com", "pay.stripe.com", "checkoutshopper-live.adyen.com", "checkoutshopper-test.adyen.com", "assets.braintreegateway.com", "checkout-web-components.checkout.com", "js.mollie.com", "pay.mollie.com", "www.paypal.com", "secure.worldpay.com" }` (rules may replace with `providers = ...` in `[card:NAME]`).
  - `pub fn validRequestDomain(d: []const u8, allow_local: bool) bool` — at least one dot, letters/digits/hyphens, not an IP, not in a compiled list of common public suffixes (com, net, org, eu, pl, de, si, uk, co.uk, com.pl, com.au, co.jp, …~60); `localhost`/`127.0.0.1` only when `allow_local`.
  - `pub fn hostMatches(host: []const u8, domain: []const u8) bool` — equal, or ends with `"." ++ domain`.
  - `pub const Chain = struct { pub fn push(c: *Chain, url: []const u8) void; pub fn topAllowed(c: Chain, domain, providers) Verdict }` — `Verdict = union(enum) { shop, provider_from_shop, refused: []const u8 }`: the first address must be on `domain`; a later top address is allowed if on `domain`, or on a provider host **and** an earlier address in the chain was on `domain`.
  - `pub fn fieldFrameAllowed(frame_origin_host: []const u8, top_host: []const u8, providers) bool` — same host as top, or on providers.
  - `pub const Field = enum { number, exp, exp_month, exp_year, csc, holder }` and `pub fn fieldOf(autocomplete: []const u8) ?Field` (`cc-number`, `cc-exp`, `cc-exp-month`, `cc-exp-year`, `cc-csc`, `cc-name`, case-insensitive, may be preceded by section/billing tokens).
  - `pub fn expText(f: Field, m: u8, y: u16, maxlen: ?u32) []const u8` → `MM/YY`, `MM`, `YY` or `YYYY` by maxlength.
  - `pub fn overLimits(card: rules.Card, amount: rules.Money, month_total: ?u64) ?[]const u8` — reason text or null; currency not named → "this card's rules name no limit in XXX".
- [ ] **Step 1: Failing tests:** Review Focus 1 table for `validRequestDomain`; `hostMatches("www.shop.example","shop.example")` true, `("evilshop.example","shop.example")` false; chain cases: [shop → checkout.stripe.com] provider_from_shop; [checkout.stripe.com] refused; [shop → evil.example] refused; [shop → stripe → evil.example] refused; `fieldOf("shipping cc-number")` = number; `overLimits` over per-payment, over month, unknown currency.
- [ ] **Step 2:** run → fail. **Step 3:** implement. **Step 4:** `zig build unit -Dtest-paths` passes.
- [ ] **Step 5: Commit** `keygate: checkout's page and limit checks`.

### Task 3: keygate's Chrome over a pipe

**Files:**
- Create: `keygate/src/checkout/cdp.zig`, `keygate/src/checkout/browser.zig`, `keygate/src/checkout/testpage.zig` (a tiny HTTP server on 127.0.0.1 for tests: a shop with a provider frame on a second port, a shop with its own card form, an attacker page framing the provider, a shop page whose link goes to the provider port)

**Interfaces:**
- Produces:
  - `browser.find(a, env) !?[]const u8` — same order as `harness/src/page.zig` (`/Applications/Google Chrome.app/...` and the Chromium/Edge paths there; `path_names` on PATH; Windows Program Files paths); `KEYGATE_CHROME` honoured only in `-Dtest-paths` builds.
  - `cdp.Session.open(gpa, io, chrome_path, profile_dir, headless: bool) !*Session` — flags `--remote-debugging-pipe --user-data-dir=DIR --no-first-run --no-default-browser-check --disable-extensions --disable-sync --password-store=basic --use-mock-keychain` (+ `--headless=new` when headless); Windows via `--remote-debugging-io-pipes` as `harness/src/cdp.zig` does (copy that launch code; keygate must not import harness).
  - `Session.call(arena, method, params_json, session_id: ?[]const u8) !std.json.Value`, `Session.events(arena) ![]Event` (drains), `Session.close()`.
  - Port the spike's findings: `Target.setDiscoverTargets`, `Target.setAutoAttach {flatten:true}` on the page session; an iframe target's URL comes from `Target.targetInfoChanged`.
- [ ] **Step 1: Failing test** (skipped with `error.SkipZigTest` when `browser.find` is null): `test "a provider frame on another origin is its own target and takes typed text"` — open the test shop, find the iframe target on the provider port, type into `[autocomplete=cc-number]` with `DOM.focus` + `Input.insertText`, read back the value inside the frame (test-only `Runtime.evaluate`) → ends with "4242"; the top page's `contentDocument` read → null.
- [ ] **Step 2:** run → fail. **Step 3:** implement. **Step 4:** passes on this Mac (headless, temp profile; `pkill` nothing — the test closes its own Chrome).
- [ ] **Step 5: Commit** `keygate: a DevTools client over a pipe for checkout`.

### Task 4: `keygate checkout`

**Files:**
- Create: `keygate/src/checkout/run.zig`
- Modify: `keygate/src/main.zig` (`checkout` and `checkout status`), `keygate/scripts/smoke.sh`, `keygate/README.md` (Checkout section, its Limits from the spec)

**Interfaces:**
- Consumes: Tasks 1–3.
- Produces:
  - Request on stdin (one JSON object, unknown fields refused): `{"card","payee_domain","amount","currency","url","cookies":[{name,value,domain,path,secure,httpOnly,expires?,session?}]}`; answer on stdout `{"ok":true,"outcome":"paid"|"closed"}` or `{"ok":false,"why"}` (exit 1).
  - `checkout-open` file in the log's folder, holding keygate's pid, created with exclusive create under the wallets' lock (exists and pid alive → refuse "a checkout window is already open"; pid gone → replace), removed on every exit path.
  - `keygate checkout status` → prints `open PID` (exit 0) or `none` (exit 1).
  - Log lines `{"time","card":NAME,"action":"checkout","result":"opened"|"refused"|"paid"|"closed","payee":DOMAIN,"amount":"42.00","currency":"EUR","reason"?}`; `per_month` sums the amounts of `opened` lines of the card's UTC month (shared lock read, as `countSigned`).
- Flow: parse → rules (card exists, payee allowed, not expired, limits incl. month) → log `opened` → temp profile dir (deleted in `defer`) → Chrome visible → set cookies (only those whose domain `hostMatches` the payee; others dropped) → open a first page in the window (a `data:text/html` page keygate writes, title "Checkout") that says "Approved: {amount} {currency} to {domain}. Card ****{last4}. keygate fills the card on the shop's checkout page; you press the shop's Pay button." with one button "Continue to the shop"; keygate navigates to `url` only after that click (seen via `Runtime.addBinding`; in `-Dtest-paths` builds with `KEYGATE_CHECKOUT_HEADLESS=1` it continues at once) — the shop's own page is never changed by keygate → track top-frame navigations into `Chain` → when the top verdict is `shop`/`provider_from_shop` and card fields are present (polled every 500 ms for up to 10 min), fill once (number, expiry by field kind, csc, holder) in the frame(s) allowed by `fieldFrameAllowed` → after the fill, `paid` when the top page navigates away from the address it had at fill time; `closed` when the window/target closes or after 30 min.
- [ ] **Step 1: Failing smoke checks** (headless, test pages from Task 3 via a small `keygate-testshop` executable added to build.zig like `keygate-echo`): fill on provider-frame shop and own-form shop then a scripted click on the shop's Pay (test-only, via the test page's own JS timer submitting after the field has 16 digits) → `paid`; refusals: over `max_per_payment`, over `per_month` after two opens, unlisted payee, expired card, unknown currency, `url` on the provider host directly, `http://` page in a normal-paths check (unit-level), attacker page framing the provider → no fill, `closed` after the window closes; second concurrent checkout → refused; the card number appears in no stdout, stderr or log (grep for `4242424242424242` and `424242` in all outputs → none).
- [ ] **Step 2:** run → fail. **Step 3:** implement. **Step 4:** `zig build test -Dtest-paths` passes; also `zig build` (normal) builds and `keygate checkout` with no Chrome found answers `{"ok":false,"why":"no Chrome or Chromium was found"}`.
- [ ] **Step 5: Commit** `keygate: checkout in a window of its own`.

### Task 5: spendmcp

**Files:**
- Create: `spendmcp/` with `build.zig`, `build.zig.zon` (version 0.1.0), `LICENSE` (copy keygate's), `README.md`, `src/main.zig` (CLI + `serve`), `src/server.zig` (MCP on stdio, modelled on `yieldmcp/src/server.zig`), `src/record.zig`, `src/rules.zig`, `src/keygate.zig` (runs the program), `src/standin_keygate.zig` (test stand-in), `scripts/smoke.sh`, `examples/spend.ini`

**Interfaces:**
- Rules file (`spend.ini`, path from `--rules` or `SPENDMCP_RULES`): `card = NAME` (required), `keygate = PATH` (default `keygate` on PATH), `payees = a.example, b.example` (optional), `budget_per_payment = 50 EUR`, `budget_per_month = 200 EUR` (optional, same Money syntax as keygate — reimplement `parseAmount` with the same table; no import).
- State folder (`--state` or `SPENDMCP_STATE`): `record.jsonl` (one line per event: `request`, `checkout`, `outcome`), `handover/ID.json` (0600; deleted after use).
- Tools (exact names and schemas; descriptions plain): `spend_request`, `spend_checkout`, `spend_status`, `spend_list` as in the spec's spendmcp section. Request ids: `r` + 8 hex from secure random. `spend_request` answers `{"id","outside":["not on your payees list"|"over your budget per payment"|"over your monthly budget"]}`.
- `spend_checkout` spawns keygate with the request JSON on stdin (cookies from the hand-over file if present), returns `opened` at once; a thread waits for the child, parses its answer and writes the `outcome` line. Statuses from the record's last line for the id; a `checkout` line with no `outcome` after the server restarted → `unknown (see keygate's log)`.
- CLI: `spendmcp serve`, `spendmcp list`, `spendmcp status ID`.
- [ ] **Step 1: Failing tests:** record round trip; rules parsing; `outside` reasons; MCP `tools/list` names; smoke: request → checkout against `spendmcp-standin-keygate` (answers `paid` after 200 ms, records its stdin to a file) → status `open` then `paid`; the hand-over file is passed and deleted; nothing in `record.jsonl` or any answer contains a cookie value or card digits; a request with amount `0` or currency `XXX` refused.
- [ ] **Step 2:** run → fail. **Step 3:** implement. **Step 4:** `cd spendmcp && zig build test` passes.
- [ ] **Step 5: Commit** `spendmcp: requests, the record and checkout through keygate`.

### Task 6: harness integration

**Files:**
- Modify: `harness/src/connectors.ini` + `harness/src/connectors.zig` (a `spendmcp` entry: command `spendmcp serve`, `money = spend_checkout`), `harness/src/gate.zig` (ctx fields `away: bool`, `checkout_open: bool`), `harness/src/core.zig` (fill them: away from the household away state, checkout from `keygate checkout status`, cached 2 s), `harness/src/web.zig` (action `hand_over`), `harness/src/ocr.zig` or wherever `ocr.check` lives (card numbers), harness tests, `harness/README.md`

**Interfaces / decisions:**
- Gate: `.money` with subject `spendmcp/spend_checkout` and `ctx.away` → deny "a checkout needs you at this computer; away mode is on". When `ctx.checkout_open`, every call the gate would allow as a desktop's acting call in a live session (the path that returns `live_why`), and every `.mcp`/`.money` call to the servers `kvmmcp`, `deskmcp`, `headsight` that is not a read, → deny "a checkout window is open; desktop control waits until it closes".
- Web: schema enum gains `hand_over` with `request` (string). It needs an open session; takes `Network.getAllCookies`, keeps those whose domain matches the request's `domain` (read from spendmcp's record via `spendmcp status ID --json`, which Task 5 adds if missing), writes `handover/ID.json` in spendmcp's state folder (the path harness gives spendmcp in the connector's env), answers "handed over N cookies for DOMAIN". The cookies never go into the output.
- Pictures: in the check that keeps back pictures holding stored secrets, also keep back a picture whose recognised text holds a Luhn-valid run of 13–19 digits (spaces or dashes between groups allowed), with the same note and log line naming "a card number". (Decision: this replaces the spec's "last four digits and name", which can't recognise a full number and would flag ordinary text; it needs no card data in harness.)
- [ ] **Step 1: Failing tests:** gate: away denies `spendmcp/spend_checkout`, not away asks; checkout_open denies a live acting call and `kvmmcp/kvm_click`, allows `kvmmcp`'s read tools; web: `hand_over` against a local page setting two cookies on 127.0.0.1 and one on another host writes a file with the two, output has no cookie value; pictures: an MCP picture whose text has `4242 4242 4242 4242` is kept back, one with `1234 5678 9012 3456` (Luhn-invalid) is passed.
- [ ] **Step 2:** run → fail. **Step 3:** implement. **Step 4:** `cd harness && zig build test` passes (through `lockrun.sh`; check disk first).
- [ ] **Step 5: Commit** `harness: spendmcp, hand_over, checkout and away refusals, card numbers in pictures`.

### Task 7: CI, docs, handoff

**Files:**
- Modify: `.github/workflows/ci.yml` (spendmcp in the `project` matrix, the Windows rows, and the macOS `servers` group), `README.md` (tool list), `keygate/README.md` (cards and checkout done in Tasks 1/4 — check), `harness/HANDOFF-windows-platform.md` (a section for the Windows session: what to try on Windows/Linux with temp stores only)
- [ ] **Step 1:** add the CI rows; `zig build test` for keygate (`-Dtest-paths`), spendmcp and harness locally pass.
- [ ] **Step 2:** commit `CI and docs for spendmcp`; push per the session's push rule and watch CI on all three systems; Chrome-dependent tests skip where no Chrome is installed (state the count skipped in the handoff).
