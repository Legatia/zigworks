# keygate

Lets an agent use API keys it never sees. The agent gets a placeholder and a
local URL; keygate holds the real key, checks each request against your
rules, adds the key on the way out, and masks it in what comes back.

It also holds a Solana wallet's key for a program that moves the wallet's
money (yieldmcp), and signs only transactions that pass its own checks and
your rules: see [Wallets](#wallets). And it holds payment cards, with
limits per card in the rules, and fills one into a shop's checkout page
in a Chrome window of its own, where you press Pay: see [Cards](#cards)
and [Checkout](#checkout).

```
agent ──http──▶ 127.0.0.1:7311/github/... ──https──▶ api.github.com
   placeholder        checks the rule            real key in the header
   ◀── answer with the key masked, one log line per request
```

macOS, Linux (x86_64, arm64) and Windows (x86_64). One binary, nothing
beyond the Zig standard library (and the system's Security framework on
macOS). Values live in the macOS Keychain, the Windows Credential Manager,
or on Linux in files only you can read.

**State: 0.1.0. Its unit tests and an end-to-end script against a stand-in
service run in CI on Linux, Windows and macOS. Not yet used with an agent
day to day.** What those tests leave out:

- **https against a real service.** The unit tests put a stand-in https
  service behind the gateway (TLS 1.3, a certificate of its own making for
  `localhost`; `src/tls_server.zig`, which is in the tests only) and check
  that a request goes through when that certificate is trusted, and is
  refused when it is not or when it is for another name. The tests hand the
  gateway that one certificate, so reading the system's certificates is
  covered by no test, nor is TLS 1.2; the end-to-end script uses plain
  http. Against a real service https has been run by hand only, on macOS
  (httpbin.org, with a dummy key); never on Linux or Windows.
- **The system stores.** The tests keep their values in a temporary
  directory. The macOS Keychain and the Windows Credential Manager are used
  by one test that runs only when asked for (see [Build](#build)); the
  Windows store has been compiled, not run.
- **Typing a value.** `keygate add` reading a value at a terminal with the
  echo off has no test (the tests use `--stdin`); its Windows console
  branch has never run.

- **Wallets.** `wallet sign` is tested against a stand-in Solana RPC
  (`keygate-standin`) with transactions built in Kamino's shapes; no
  real RPC, transaction or key. The system's check before `wallet
  export` and `wallet remove` (LocalAuthentication on macOS) has been
  compiled, never run: the tests
  put a check of their own in its place. The fixed paths of the wallet
  commands (below) are covered by a unit test; the smoke scripts use a
  `-Dtest-paths` build. On macOS the smoke script checks that the
  installed keygate ignores `DYLD_INSERT_LIBRARIES` (and that a build
  without the hardened runtime doesn't, so the check means something).
- **Cards.** `card add` and `card remove` at a terminal have no
  automated test (the smoke script checks that they refuse a pipe); they
  have been run by hand on macOS against a test store, with Stripe's test
  number.
- **Checkout.** The tests run Chrome headless, against local test pages
  (`keygate-testshop`) under `.test` names, over http, with Stripe's test
  number; a test build goes on past "Continue to the shop" by itself. The
  visible window (a normal build), a real shop, a real payment provider's
  frames and a 3-D Secure check have not been run. Headless runs were
  made on macOS only; on a CI machine without Chrome the window tests are
  skipped.

See also [Limits](#limits).

## Quick start

1. Write the rules, `~/.config/keygate/rules` (`%APPDATA%\keygate\rules` on
   Windows), and make sure only you can change it (`chmod 600`). keygate
   refuses a rules file that other users can write to, except on Windows,
   where it does not check (see [Limits](#limits)):

   ```ini
   [github]
   upstream = https://api.github.com
   header = Authorization: Bearer {secret}
   allow = GET /repos/me/scratch/
   allow = POST /repos/me/scratch/issues
   expires = 2026-12-31
   env = GITHUB_TOKEN
   ```

2. Store the value. It is typed at the terminal and not shown; never paste
   it into the agent's chat:

   ```
   $ keygate add github
   Value for github (not shown):
   Stored github in the macOS Keychain.
   ```

3. Start the gateway and give its output to the agent's environment:

   ```
   $ keygate serve --env-file ~/.keygate.env
   keygate 0.1.0: listening on 127.0.0.1:7311, logging to ~/.local/state/keygate/log.jsonl
   Give the agent these (placeholders, not the values):
   GITHUB_TOKEN=kg-github-3f9c…
   KEYGATE_GITHUB_URL=http://127.0.0.1:7311/github
   ```

4. The agent calls the URL with the placeholder where the key would go:

   ```
   curl -H "Authorization: Bearer $GITHUB_TOKEN" "$KEYGATE_GITHUB_URL/repos/me/scratch/issues"
   ```

   SDKs that take a base URL work the same way: base URL
   `$KEYGATE_GITHUB_URL`, key `$GITHUB_TOKEN`.

## Rules

One section per secret; its name is lowercase letters, digits, `-` and `_`,
at most 64 characters. Nothing is sent that no `allow` line names.

| Key | Meaning |
|---|---|
| `upstream` | `https://host[:port][/base]`. `http://` only for this machine. |
| `header` | The header the real value goes in; `{secret}` marks where. |
| `allow` | `METHOD /path-prefix`, one per line; `*` for any method. A prefix ends at a path segment: `/repos/me` covers `/repos/me/x`, not `/repos/meow`. |
| `expires` | `YYYY-MM-DD` or `YYYY-MM-DDTHH:MMZ`, UTC. After it, every request is refused. |
| `env` | The variable name for the placeholder (and for `keygate run`). Default `KEYGATE_<NAME>`. |

## What the gateway does with each request

Refused, with a line in the log, when:

- the Host header is not this gateway (a web page using DNS rebinding);
- it doesn't carry the secret's placeholder in some header (any other
  program on the machine, or a browser);
- its path has `..`, `//`, a backslash, or an encoded `/`, `.`, `\` or `%`
  (paths that could mean a different path upstream than the rule saw);
- a header or the path has a line break or another control character (a
  service could read a second request in it, one no `allow` line covers),
  or the body ends before its announced length;
- no `allow` line covers the method and path, or the rule has expired;
- it asks for an upgrade (WebSocket) or `CONNECT`.

Otherwise the request goes upstream with the placeholder's headers removed,
the rule's header added with the real value, `Accept-Encoding: identity`,
and nothing else changed. Redirects are not followed. The answer comes back
whole, with the value masked as `[keygate:NAME]` in the body and headers:
the value itself, its hex, its percent-encoding and its base64 at any
alignment (as in a `Basic` header). An answer the service sends compressed
anyway is refused, since it can't be checked.

The log (`~/.local/state/keygate/log.jsonl`) gets one JSON line per request:
time, secret, method, path without the query, allowed or denied and why,
status, and how many values were masked. Neither the value nor the
placeholder is ever written to it.

## keygate run: the weaker mode

Some tools need the real value: `gh`, `npm publish`, a database client.

```
keygate run github -- gh issue list
```

puts the value in that one command's environment (as `env` names it) and
masks it in the command's output. This is weaker than the gateway, and
keygate says so each time: the command, and anything it starts, can read
the value and send it anywhere. Masking catches accidents, not a program
that sets out to disguise a value (printing it as character codes, for
example). Use the gateway where the service has an HTTP API.

## Wallets

keygate can hold a Solana wallet's key that an agent's program uses and
never holds. keygate makes the key, keeps it in the same store as API
keys (as `wallet-NAME`), and signs a transaction only after checking it
against the wallet's rules and with the same checks the program runs
(`src/wallet/`, which yieldmcp imports).

```
$ keygate wallet new yield
7xKX…q4Tb
Made wallet yield. Its key is kept in the macOS Keychain and has never been shown. It signs nothing until the rules have a [wallet:yield] section.
```

There is no import: a wallet keygate holds has a key that has never been
anywhere else. Fund it by sending to its address from your wallet app.

In the rules file, beside the API keys' sections:

```ini
[wallet:yield]
chain = solana
rpc = https://api.mainnet-beta.solana.com
markets = 7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF
vaults = HDsayqAsDWy3QvANGqh2yNraqcD8Fnjgh73Mhb3WRS5E
max_cu_price = 1000000
rent_cap = 20000000
per_day = 8
```

| Key | Meaning |
|---|---|
| `chain` | `solana`, the only one. Required. |
| `rpc` | The RPC keygate reads lookup tables from and simulates on. `http://` only for this machine. Required. |
| `markets` | Kamino lending markets it may sign deposits to: addresses, or `any`. Default: Kamino's main market only. Withdrawals are signed from any market, vault or token, since they only bring money back; a stop still works after a list is narrowed. |
| `vaults` | Kamino Earn vaults it may sign deposits to: addresses, or `any`. Default: none. With no `vaults` line no vault deposit is signed. |
| `mints` | Tokens it may sign deposits of: mint addresses, or `any` (default). |
| `max_cu_price` | Highest compute-unit price, micro-lamports. Default 1000000, at most 10000000. |
| `rent_cap` | Most lamports of new-account rent per transaction. Default 20000000. |
| `per_day` | Signatures per UTC day, counted from the log. Default 8. |
| `expires` | As for API keys: after it, nothing is signed. |

**What `any` risks.** Anyone can make a Kamino lending market or an Earn
vault, and a vault's admin can move what is deposited into a market of
their own. With `markets = any` or `vaults = any`, a deposit into such a
market or vault is signed if the program asking (or anyone running
`keygate wallet sign` as you) asks for it; the checks make sure the money
goes where the transaction says, not that the place is sound. Name the
markets and vaults you have chosen.

An API key's section may not be named `wallet-…`, and `keygate add` and
`rm` refuse such names: those are wallets' keys.

**Where the wallet commands look.** In a normal build they ignore
`KEYGATE_RULES`, `KEYGATE_LOG`, `KEYGATE_STORE`, `HOME`, `XDG_*` and
`APPDATA`: the rules are `~/.config/keygate/rules`, the log
`~/.local/state/keygate/log.jsonl` and on Linux the store
`~/.local/share/keygate/secrets`, with the home folder taken from the
system's user records (getpwuid on macOS, `/etc/passwd` on Linux); on
Windows `keygate\rules` in Roaming AppData and `keygate\log.jsonl` in
Local AppData, from the system's known folders. Otherwise whoever runs
`keygate wallet sign` could point it at other rules (another RPC, which
can fake the lookup tables and the simulation) or another log (which
empties `per_day`). It also means a sandbox that makes
`~/.config/keygate` read-only for an agent does protect the wallet's
rules, which an environment variable would get around. On macOS and
Linux the rules file must belong to you, and it and every folder up to
your home folder must be closed to group and others; the file is checked
and read through one descriptor, so it can't be swapped in between. A build made with
`-Dtest-paths` honours the variables; the tests use one, a release never
does.

| Command | What |
|---|---|
| `keygate wallet new NAME` | makes a key from the system's secure random numbers, stores it, prints the address. Refuses if one is stored. |
| `keygate wallet address NAME` | prints the address. |
| `keygate wallet sign NAME` | one request on standard input, one answer on standard output (below). |
| `keygate wallet export NAME` | at a terminal, after the name is typed again and, on macOS, the system's check that you are there (Windows and Linux have no such check): prints the key once, as base58 of the 64-byte secret key (the form wallet apps import). Anyone who sees it can take the wallet's money. |
| `keygate wallet remove NAME` | at a terminal, after the address is typed again and the same check: removes the key. Money left in the wallet is lost unless the key was exported first. |

"At a terminal" means standard input and output are both a terminal
(isatty on macOS and Linux; a console on Windows, by GetConsoleMode, so
the terminals of MSYS2 and Cygwin, which are pipes, don't count). A
program can make a pseudo-terminal, so that alone doesn't show you are
there. The system's check does:

- **macOS:** LocalAuthentication (Touch ID, a paired watch or your
  account's password), with the wallet's name and what is to be done in
  the dialog.
- **Windows and Linux:** the system offers keygate no check that you are
  there, so the terminal check and the name or address typed again are
  all there is (see Limits). A password prompt of keygate's own would not
  help: on Windows it wouldn't be on a secure desktop, so any program
  running as you could read the password typed into it, and such a
  program can take the key from the Credential Manager with no prompt
  anyway; on Linux the key is a file you can read.

Both are logged, refused or done.

`sign` reads one JSON object:

```json
{"transaction": "<base64 of the unsigned transaction>",
 "intent": {"kind": "klend_deposit", "market": "…", "reserve": "…",
            "mint": "…", "amount": "1000000"}}
```

`kind` is `klend_deposit`, `klend_withdraw` (with `market` and `reserve`),
`kvault_deposit` or `kvault_withdraw` (with `vault` and `shares_mint`);
`amount` is a decimal string of base units (shares for
`kvault_withdraw`). The wallet and the limits come from the rules, never
from the request. It answers `{"ok": true, "signature": "<base58>",
"transaction": "<base64 of the signed transaction>"}`, or `{"ok": false,
"why": "…"}` with exit code 1. keygate doesn't send the transaction.

Before it signs, in order: the wallet's section exists and hasn't
expired; fewer than `per_day` signatures today (counted under a lock, so
signs at the same moment keep to it); the request reads; a deposit's
token, market or vault are in the section's lists; the key is stored;
then the transaction: decoded, its lookup tables read from `rpc` (each
owned by the Address Lookup Table program and not being deactivated),
every instruction checked (only Kamino Lending and Earn, Compute Budget,
Token, Token-2022, Associated Token Account, System and Address Lookup
Table; no token transfer, approval or change of authority; no transfer
out of the wallet; the wallet the fee payer and the only signer; the
compute price and new accounts within the caps; what a withdrawal pays
out, and a vault deposit's shares, go to the wallet's own associated
token account; the token programs, Kamino Farms, System and the sysvars
at their places in Kamino's instructions), simulated, and the wallet's
balances before and after compared with what was asked: only the token
deposited may fall, what is withdrawn must arrive, and SOL may fall by
the fees and the rent cap only. A simulation answer without its four
balance lists, or whose token lists leave out a token account of the
wallet's that the transaction writes, is refused. It signs the message
with Ed25519 and puts the signature in slot 0.

Every `new`, `sign` (signed or refused, with why), `export` and `remove`
is a line in the log, with the wallet's name and address and, for a
signature, its kind, amount and signature. The key is never in the log.

## Cards

keygate can hold a payment card for checkouts you approve. It is kept in
the same store as API keys (as `card-NAME`) and never shown again; there
is no export, since you have the card. `keygate checkout` uses it (see
[Checkout](#checkout)).

Use a separate virtual card with a low limit set in your bank's app, not
your main card.

```
$ keygate card add shop
Use a separate virtual card with a low limit set in your bank's app, not your main card. keygate types it only into the shop's own checkout page, after you approve.

Card number (not shown):
Expiry, MM/YY (not shown):
Security code (not shown):
Name on the card (not shown):
Stored card shop (****4242) in the macOS Keychain. It is used only for the checkouts the rules' [card:shop] section allows.
```

| Command | What |
|---|---|
| `keygate card add NAME` | at a terminal: reads the number (spaces allowed), the expiry, the security code and the name on the card, with the echo off; checks the number's check digit (Luhn) and that the card hasn't expired; stores it. Refuses if a card is stored as NAME. |
| `keygate card list` | the stored cards, one line each: `shop  ****4242`. |
| `keygate card remove NAME` | at a terminal, after the card's name is typed again: removes it. |

"At a terminal" is as for the wallet commands. The card commands use the
wallet commands' fixed paths, and the same lock. Every add and remove is
a line in the log with the card's name; what is on the card never is.
`card list` reads the names from those lines and shows the cards still
stored.

In the rules file, a section per card says which checkouts it may pay:

```ini
[card:shop]
payees = shop.example, other.example
max_per_payment = 100 EUR, 120 USD
per_month = 300 EUR, 360 USD
expires = 2027-06-30
```

| Key | Meaning |
|---|---|
| `payees` | The shops' domains, or `any`. Required. |
| `max_per_payment` | The most one checkout may be, per currency: `100 EUR, 120 USD`. Required. |
| `per_month` | The most a calendar month's checkouts (UTC) may add up to, per currency. Required, with the same currencies as `max_per_payment`. |
| `expires` | As for API keys: after it, no checkout. |
| `providers` | The payment providers' hosts whose pages and frames may get the card, replacing the built-in list (Stripe, Adyen, Braintree, Checkout.com, Mollie, PayPal's card fields, Worldpay). Optional. |

Currencies: EUR, USD, GBP, PLN, CHF, CZK, SEK, NOK, DKK, HUF, RON, BGN,
JPY, CAD, AUD. An amount has at most its currency's decimals (ISO 4217:
two, none for JPY). A checkout in a currency the section doesn't name is
refused: keygate has no exchange rate.

An API key's section may not be named `card-…`, and `keygate add` and
`rm` refuse such names: those are cards.

## Checkout

`keygate checkout` opens a Chrome window of its own and fills a stored
card into a shop's checkout page. You read the total on the shop's page
and press the shop's Pay button; keygate never presses it.

Use a separate virtual card with a low limit set in your bank's app, not
your main card. If the computer itself is taken over, that limit is the
only one that holds.

The request is one JSON object on standard input:

```json
{"card": "shop", "payee_domain": "shop.example", "amount": "42.00", "currency": "EUR",
 "url": "https://shop.example/checkout",
 "cookies": [{"name": "sid", "value": "…", "domain": ".shop.example", "path": "/",
              "secure": true, "httpOnly": true, "expires": 1798761600}]}
```

| Field | |
|---|---|
| `card` | The card's name, as in `[card:NAME]`. |
| `payee_domain` | The shop's domain. Not an IP address, `localhost`, a single label or a public suffix (`com`, `co.uk`; a compiled list of common ones, not the whole Public Suffix List). |
| `amount`, `currency` | `"42"`, `"42.5"` or `"42.50"`, at most the currency's decimals; compared exactly in cents (yen for JPY). |
| `url` | The checkout page: https, on `payee_domain` or under it. A payment provider's page handed in directly is refused: anyone can make one for their own account. |
| `cookies` | Optional. The shop's cookies in DevTools' shape (`Network.getAllCookies`; its other fields are taken too). Only those whose domain is `payee_domain`, under it, or a parent of it that a shop can have (`.shop.example` for `www.shop.example`; never a public suffix) are set; the others are dropped. |

Any other field is refused. The answer, on standard output when the
window has closed:

```
{"ok":true,"outcome":"paid"}     the card was filled, then the page left that address
{"ok":true,"outcome":"closed"}   the window was closed, or its 30 minutes ran out, otherwise
{"ok":false,"why":"..."}         refused, no window (exit 1)
```

Told to end (Linux and macOS: SIGTERM, SIGINT, SIGHUP), keygate gives no
answer: it closes the window and ends by that signal (see step 2).

What it does:

1. Checks the card's section: `payees`, `expires`, the card stored and
   not expired, the amount within `max_per_payment` and, with the amounts
   of the card's checkouts opened this month (UTC) in that currency,
   within `per_month`. A second checkout while a window is open is
   refused ("a checkout window is already open").
2. Starts Chrome with a new profile in the temporary folder (`TMPDIR`,
   else `/tmp`; on Windows `TEMP`), its card saving, autofill and
   password manager off, over a pipe that only keygate holds. The shop's
   pages run in a browser context of their own kept in memory, as a
   private window's are: their cookies, storage and form state are not
   written to the profile, and Chrome can't restore the window after a
   crash. Chrome is
   taken only from a fixed place, never from PATH: the rules'
   `[checkout] chrome` if set, else Google Chrome or Chromium where they
   install (macOS: `/Applications`; Linux: `/usr/bin/google-chrome`,
   `/usr/bin/google-chrome-stable`, `/usr/bin/chromium`,
   `/usr/bin/chromium-browser`, `/opt/google/chrome/chrome`; Windows:
   Chrome, Chromium or Edge under Program Files). A Chromium that runs as
   a snap is passed over (it has a /tmp of its own, where the window's
   profile isn't); with only that one, the checkout is refused and says
   why. Core dumps are off while keygate holds the card. The profile is
   deleted when the window
   closes; if keygate is killed first, the next checkout deletes it (its
   path is noted in `checkout-profile-path` beside the log). On Linux and
   macOS, SIGTERM, SIGINT or SIGHUP while the window is open closes it
   at once (Chrome is in a process group of its own, which a signal to
   keygate's doesn't reach): the profile is deleted and the outcome
   logged as `unknown`, saying keygate was told to end (the owner may
   have pressed Pay); then keygate ends by that signal, with no answer.
   Chrome, ended at once, may leave a temporary file of its own beside
   the profile (a download of its own under way); the profile, and the
   folder Chrome keeps for its single instance, are removed.
   SIGTERM and SIGINT are caught even when whoever started keygate
   ignored them; SIGHUP ignored (nohup) stays ignored. It sets the
   shop's cookies in the window's context.
3. Logs `opened` once Chrome has started. Every opened checkout counts
   toward `per_month`, whatever its outcome: you may press Pay and close
   the window before keygate sees the page change. A Chrome that doesn't
   start (or ends at once) is logged `refused` and not counted.
4. Shows a first page: "Approved: 42.00 EUR to shop.example. Card
   ****4242. keygate fills the card on the shop's checkout page; you
   press the shop's Pay button." Compare that amount with the shop's
   total before you press Pay.
5. After you press "Continue to the shop", opens `url` and follows every
   address the window's top page goes to. It fills the card once (number,
   expiry, security code, name on the card), into fields found by their
   `autocomplete` names (`cc-number`, `cc-exp`, `cc-exp-month`,
   `cc-exp-year`, `cc-csc`, `cc-name`) that are empty, when:
   - the top page is on `payee_domain`, or is a payment provider's page
     the window reached from a page of the shop that was shown in it (by
     the shop's redirect or a click), with no other domain in between. A
     provider's page that `url` redirects to before any page of the shop
     was shown doesn't count: through an open redirect on the shop it
     could be anyone's hosted checkout;
   - each field is in the top page itself or in a provider's frame, and
     every frame above it is the top page's or a provider's (a provider's
     frame inside another site's frame gets nothing); and
   - the page and the frame are https.

   Otherwise it fills nothing, and you can type the card yourself. It
   looks for the fields every half second for up to 10 minutes.
6. You press Pay and answer the bank's check if one comes. The window
   stays open until you close it, and closes by itself at most 30 minutes
   after it opened.

`keygate checkout status` prints `open PID` (exit 0) while a window is
open, else `none` (exit 1). While a window is open, keygate holds an
exclusive lock on `checkout-open` in the log's folder, which names its
process id; the system lets go of the lock when keygate ends, however it
ends. A window is open only while that lock is held: a `checkout-open`
nobody holds is left over and ignored, whatever process id it names
(process ids are reused). harness refuses its desktop-control tools while
a window is open.

Each checkout is a log line when it is refused or opened and one when it
ends:

```
{"time":"…","card":"shop","action":"checkout","result":"opened","payee":"shop.example","amount":"42.00","currency":"EUR"}
{"time":"…","card":"shop","action":"checkout","result":"closed","payee":"shop.example","amount":"42.00","currency":"EUR","reason":"nothing was filled: …"}
```

A window keygate was told to end (a signal) ends `unknown`: it closed
before its page could show whether Pay was pressed.

Any error inside keygate is answered the same way
(`{"ok":false,"why":"keygate could not run the checkout (…)"}`).

When Chrome is somewhere else, the rules file says where, as an absolute
path:

```ini
[checkout]
chrome = /opt/google/chrome/chrome
```

The path and its folders should not be writable by your user, since this
program receives the card.

`result` is `opened`, `refused`, `paid`, `closed` or `unknown`. The card's number,
expiry, security code and name, and the cookies' values, are never in a
log line, an answer or an error. What Chrome sends keygate (a form the
shop posts can hold the card) is kept in memory that is zeroed before it
is let go.

## Limits

- **Same user, same machine.** keygate keeps the key out of the model's
  context and limits what requests can do with it. It is not a wall against
  an agent that runs arbitrary commands as you: such an agent can edit the
  rules file before the next `serve`, read the Linux store's files, or ask
  the Keychain (which normally asks you first). For that, run the agent in
  a sandbox or as another user, where only the gateway's port is reachable.
- **Allowed is allowed.** A rule bounds which calls the key can make, not
  what the agent does with the answers. Keep `allow` lines narrow: write
  endpoints on public services (comments, gists) are how keys and data have
  leaked through allowed hosts.
- **No streaming.** Answers are read whole (up to 64 MiB) before they are
  masked and passed on, so streamed answers (server-sent events) arrive at
  once at the end. Requests up to 32 MiB.
- **Header credentials only.** A key that goes in the query string or the
  body is not supported.
- **Masking is a guard against accidents.** In tests by others, models that
  could read a value got it past output redaction by encoding it first. The
  gateway's protection is that the agent never has the value; masking only
  stops the service from handing it back.
- **Keychain prompts.** On macOS, each new build of keygate is a new program
  to the Keychain, which may ask once before giving it a value it stored
  with an earlier build. The Keychain trusts the exact binary, so the
  re-signing below makes it ask again too.
- **macOS: an ad-hoc signature with the hardened runtime.** keygate's
  build signs the installed binary again (`codesign -s - -o runtime`, no
  entitlements), so dyld ignores `DYLD_INSERT_LIBRARIES` and no code can
  be put into the program the Keychain gives the key to. That holds only
  while System Integrity Protection is on, as it is unless you turned it
  off (`csrutil status`). An ad-hoc
  signature is not a Developer ID one: it says nothing about who built
  the binary, and macOS treats a downloaded copy as from an unidentified
  developer. Signing with a
  Developer ID is the owner's to do.
- **Linux store.** Files in `~/.local/share/keygate/secrets`, mode 600 in a
  700 directory; not encrypted. The Secret Service (GNOME Keyring, KWallet)
  is not used yet.
- **Wallets: same user, same machine.** A program running as you can
  run `keygate wallet sign` itself; the checks and the rules still apply
  to what it asks. On Linux the key is a file only you can read, which
  such a program can also read. The Keychain asks before giving the key
  to a program other than the keygate that stored it. On Windows any
  program running as you can read the key from the Credential Manager
  with no prompt.
- **Wallets: Windows and Linux have no owner's check.** `export` and
  `remove` there need only a terminal, which a program can make; such a
  program could take the key from the Credential Manager or the key file
  anyway.
- **Wallets: no cap per token.** `per_day` and the markets and vaults
  lists bound how often and where money may go, not how much of a token;
  a cap per mint is the owner's call and not in this build.
- **Wallets: the obligation's owner isn't read.** keygate doesn't read
  the obligation account's owner field; Kamino Lending itself refuses a
  deposit or withdrawal for an obligation the signer doesn't own.
- **Wallets: the rules are enforced on this computer, not on the
  chain.** Limits the chain enforces would need a smart-account wallet;
  not in this build.
- **Wallets: a signed transaction is good until its blockhash expires.**
  keygate hands the signed transaction back and doesn't send it; whoever
  holds it can send it once within that time (about a minute), but
  nothing else.
- **Wallets: not a hardware wallet.** The key is in the system's store,
  and a seed in memory only while it is used (then wiped).
- **Checkout: a shop's own page can read the card.** When the card
  fields are on the shop's page rather than in a provider's frame, the
  shop's scripts can read the card once keygate has filled it. That is the
  shop the card is for.
- **Checkout: "paid" doesn't mean the payment went through.** It means
  the page left the address it had when the card was filled. Only the
  shop's receipt says the payment succeeded.
- **Checkout: a shop's own redirect.** keygate refuses a provider's hosted
  checkout unless a shop page committed in the window first. A shop's own
  client-side redirect (a meta refresh or a script) commits a shop page
  first, so it can still lead on to a provider's page, one made for
  someone else's account. keygate can't tell that from the shop's own
  hosted checkout. Reading the merchant's name on that page before you
  press Pay is the guard.
- **Checkout: logins.** A checkout that needs a login the cookies don't
  carry, or a shop that blocks a new browser, needs you to log in in the
  window.
- **Checkout: other programs that control the desktop.** A program with
  control of your mouse and keyboard can press Pay in keygate's window;
  keygate can't tell its click from yours. harness refuses its own
  desktop-control tools while a window is open; other agents' are not
  stopped.
- **Checkout: the bank's limit.** If the computer itself is taken over,
  the limit on the card in your bank's app is the only limit that holds.
  Use a separate virtual card with a low limit.
- **Windows: no permission checks.** On Windows keygate does not check
  whether other users can change the rules file, and it sets no permissions
  on what it writes: the `--env-file`, the log, and the files of a
  `KEYGATE_STORE` directory get whatever their folder gives them (elsewhere
  they are mode 600, the directory 700). Keep them in a folder only you can
  open, such as your profile.

## Build

```
zig build                     # zig-out/bin/keygate
zig build test --summary all  # unit tests, then scripts/smoke.sh end to end
zig build unit --summary all  # unit tests only
```

`-Dtest-paths` builds a keygate whose wallet commands take their rules,
log and store from `KEYGATE_RULES`, `KEYGATE_LOG` and `KEYGATE_STORE`,
and whose owner's check says yes only when `KEYGATE_TEST_PRESENCE` is 1;
`zig build test` builds one of its own (`keygate-test-paths`) for the
unit tests and the smoke script. Never use it for anything else. Its
`checkout` also takes `KEYGATE_CHROME` (that Chrome, or none; with it
unset, after the install paths, in a `-Dtest-paths` build only, the usual names on PATH),
`KEYGATE_CHECKOUT_TEST_FAIL=1` (fails inside, to check the answer),
`KEYGATE_CHECKOUT_HEADLESS=1` (Chrome headless, and on past "Continue to
the shop" by itself), `KEYGATE_CHECKOUT_LIMIT_MS` (the window's time),
http pages on `localhost`, `127.0.0.1` and `.test` names, and sends
`*.test` to 127.0.0.1 (`--host-resolver-rules`); the smoke script serves
its pages with `keygate-testshop`.

The wallet module, `src/wallet/`, is exported as the module `wallet`
(`b.dependency("keygate", …).module("wallet")`); yieldmcp builds it from
`../keygate`. The smoke script runs `wallet sign` against
`keygate-standin`, a stand-in Solana RPC on 127.0.0.1.

Zig 0.17.1. No release has been published yet; build it from source.

The tests use a temporary directory and a stand-in service on 127.0.0.1,
never the system's store. To try the store of the machine you are on (the
Keychain on macOS, the Credential Manager on Windows):

```
zig build unit -Dsystem-store-tests --summary all
```

That stores, reads, replaces and removes one entry, `keygate-selftest-entry`
under the service `keygate`. On macOS the Keychain may ask for permission.
