# yieldmcp

yieldmcp keeps a Solana wallet's tokens in Kamino's lending and Earn
vaults, moving them between the wallet and Kamino products by rules in
code that the owner's file sets, as tools over MCP on stdio or on the
command line.

```
agent ──MCP, stdio──▶ yieldmcp ──https──▶ api.kamino.finance   reads; builds unsigned transactions
                         │      ──https──▶ a Solana RPC          reads, simulates, sends, confirms
                         │      ──stdin/stdout──▶ keygate        holds the key; checks again, signs
                         ├── the owner's file: goal, tokens, limits (the model can't change it)
                         └── its record: one JSON line per plan, check, transaction and outcome
```

**State: 0.1.0-dev. Nothing has ever been signed or sent for real.** What
has run: the unit tests and `scripts/smoke.sh` against `yieldmcp-sim` (a
stand-in for Kamino's API and a Solana node) on macOS, Apple silicon, on
2026-12-17; and `zig build live` the same day against Kamino's real API,
which showed that Kamino's real deposit transactions pass yieldmcp's
checks (see [What has run where](#what-has-run-where)).

## What it does, and what it doesn't

It does, with `autonomous = yes`, or with the owner's yes to a proposal:

- deposit a token from the wallet into a Kamino product the file allows
  (supply in a lending market, or an Earn vault);
- withdraw it back to the wallet when a rule says the product has become
  unsafe or the file no longer allows it;
- move it from one product to a better one of the same token, when the
  gain over a week beats the cost by the file's margins.

It doesn't, in any goal:

- **send money out of the wallet.** There is no tool, command or code
  path that builds a transfer to another address, and the checks refuse
  any transaction that would; keygate, which signs, runs the same checks
  and refuses too. The owner takes money out with `keygate wallet
  export` (at a terminal) and their own wallet app;
- swap (USDC stays USDC), borrow, or use Multiply or other leverage;
- change its goal or limits: they are the owner's file;
- decide by the model. The plan comes from a deterministic allocator
  that reads numbers only; the model explains the plan and the record;
- hold the key. keygate holds it (see [The key](#the-key)).

## The key

yieldmcp holds no key and can't read one. keygate (`../keygate`) makes
the wallet's key with `keygate wallet new NAME`, keeps it in the system's
store (the macOS Keychain, the Windows Credential Manager, a file only
you can read on Linux) and signs with it. yieldmcp gets the wallet's
address from `keygate wallet address NAME` and each signature from
`keygate wallet sign NAME`, which reads the unsigned transaction and what
was asked on standard input. keygate signs only what its rules'
`[wallet:NAME]` section allows (markets, vaults: none unless listed, tokens, the compute
price and rent caps, signatures a day) and only after running the same
checks as yieldmcp, from the same code, against its own RPC. Money
leaves the wallet only through the owner: `keygate wallet export NAME`
prints the key once, at a terminal, for a wallet app. keygate's README
has the rules and the limits (same user, same machine; enforced on this
computer, not on the chain).

## The file

An INI file; `examples/yield.ini` has every setting with a comment. A
line left out takes its default.

| setting | default | what |
|---|---|---|
| `[wallet] keygate` | `keygate` (on PATH) | keygate's program, which holds the key and signs |
| `[wallet] wallet` | required | the wallet's name in keygate (`keygate wallet new NAME`); keygate's rules need a `[wallet:NAME]` section. No key is ever in the file: a value that looks like one is refused with its line, and so is a `key_env` line (yieldmcp no longer reads a key) |
| `[solana] rpc` | required | a Solana RPC: `https://...`, or `http://` to 127.0.0.1, ::1 or localhost only. Never printed (providers put keys in it) |
| `[solana] commitment` | `confirmed` | `confirmed` or `finalized`: how final a transaction must be before the next move |
| `[kamino] api` | `https://api.kamino.finance` | Kamino's API |
| `[kamino] market` | `7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF` | the main lending market |
| `[kamino] markets` | none | more markets, `higher_yield` only |
| `[kamino] vaults` | `no` in lower_risk, `yes` in higher_yield | Earn vaults |
| `[goal] goal` | required | `lower_risk` or `higher_yield` |
| `[goal] autonomous` | `no` | `yes`: moves are made without asking |
| `[goal] tokens` | required | the mints the wallet may put to work |
| `[goal] max_share` | 50% / 100% | the most of a token in one product |
| `[goal] min_tvl_usd` | 50000000 / 5000000 | a product's size, at least |
| `[goal] enter_utilization` | 80% / 92% | a reserve takes money only below it |
| `[goal] leave_utilization` | 90% / 97% | a reserve is left above it |
| `[goal] min_buffer` | 5% / 2% | a vault's share available for instant withdrawal |
| `[goal] apy_window` | `30d` / `7d` | the APY products are ranked by (the current one where Kamino gives no other) |
| `[goal] horizon_days` | 7 | the days a move's gain is counted over |
| `[goal] min_gain_usd` | 1.00 | a move for yield must gain this much more than it costs |
| `[goal] min_gain_share` | 10% | ... and this share of the interest expected |
| `[goal] moves_per_day` | 4 | transactions a day (UTC), at most |
| `[goal] max_move_usd` | 0 (no limit) | USD a move, at most |
| `[goal] keep_sol` | 0.05 | SOL always left in the wallet for fees |
| `[goal] max_priority_microlamports` | 100000 | the highest compute-unit price a transaction may pay; at most 10000000 |
| `[goal] rent_cap_lamports` | 10000000 | the most one transaction may put into new accounts (a first lending deposit opens the wallet's lookup table, metadata and obligation: about 1.3 million lamports for the table alone) |
| `[goal] only`, `never` | none | products by address: only these (wins over the market and vault rules, never over the safety limits), never these |
| `[record] log` | required | the record, relative to the file |

Where two defaults are given, the first is `lower_risk`'s and the second
`higher_yield`'s.

## The two goals

Both only lend: plain supply in lending markets and Earn vaults, the same
token in and out.

- **`lower_risk`**: Kamino's main market only, vaults only with
  `vaults = yes`, at most half of a token in one product, big products
  (USD 50M), utilization below 80% to enter and 90% to stay, ranked by the
  30-day APY.
- **`higher_yield`**: any market named in `markets`, vaults, everything in
  the best product, products from USD 5M, utilization 92% / 97%, ranked
  by the 7-day APY.

A product is left, whatever its yield, when it breaks its goal's limits,
when its APY is below zero, when Kamino's API stops listing it, or when
Kamino refused its oracle (`ORACLE_*`) three runs in a row. Unsafe exits
come first and always; a move for yield is made only when worth it.

## How a move is checked

Kamino's API builds each transaction (`POST /ktx/klend/deposit`,
`/withdraw`, `/ktx/kvault/deposit`, `/withdraw`); yieldmcp trusts none
of it. For each move, in order:

1. it asks Kamino for the transaction (amounts in decimal; a vault
   withdrawal in shares, worked out from the vault's tokens per share;
   "all" sends exactly the shares held);
2. decodes it, loads its address lookup tables over RPC (each must be
   owned by the Address Lookup Table program; a table being deactivated
   is refused), and resolves every account;
3. checks every instruction against a list in code
   (`keygate/src/wallet/verify.zig`):
   the wallet is the fee payer and the only signer; only Kamino Lending,
   Kamino vaults, Compute Budget, Token, Token-2022, Associated Token
   Account, Address Lookup Table (the wallet's own) and System; only the
   known Kamino instructions, on the market, reserve or vault asked for;
   no token `Transfer`, `Approve` or `SetAuthority`; the wallet nowhere a
   check didn't name it; what a withdrawal pays out, and a vault
   deposit's shares, go to the wallet's own associated token account;
   the token programs, Kamino Farms, System and the sysvars at their
   places in Kamino's instructions (positions from Kamino's IDLs); a
   compute-unit price within the limit; new accounts within the rent cap;
4. simulates it and checks the balances: only the token moved (or, for a
   vault withdrawal, its shares) may leave the wallet, by no more than
   asked; what is withdrawn, and a vault deposit's shares, must arrive;
   SOL may fall by no more than the fees and the rent cap. A simulation
   answer without all four balance lists, or whose token lists leave out
   a token account of the wallet's that the transaction writes, is
   refused;
5. asks keygate to sign it (`keygate wallet sign`). keygate runs steps 2
   to 4 again, with its own rules and RPC, and signs only when they pass;
   yieldmcp checks that what comes back is the transaction it asked
   about, signed by the wallet;
6. records it as signed, sends it, and polls until it is confirmed, for
   90 seconds by the clock however slow the node is to answer. One not
   confirmed by then, or whose send failed with no status from the
   node, is never asked for again: it may still land until its
   blockhash expires, and a second one could move the same money twice.
   The run stops there, and no run, accept or stop moves anything until
   five minutes after it was signed; the next reads the wallet as it is
   then, with that transaction or without it. A process that dies while
   sending leaves the signed line, and that holds the next run the same
   way. One the node's preflight check refused (JSON-RPC -32002,
   "Transaction simulation failed") was never passed on: it holds
   nothing and isn't one of the day's moves.

Steps 2 to 4 are one function, `txcheck` in keygate's wallet module
(`keygate/src/wallet/`), which yieldmcp imports through a path
dependency on `../keygate`: both programs check with the same code.

A deposit never asks for more than the wallet holds when it is made (of
SOL, `keep_sol` and the transaction's fee and rent cap stay). Any
refusal, error or failed confirmation stops the run there, with the
reason in the record.

A run that moves, an accept and a stop hold a lock beside the record
(`<log>.lock`) while they move, so that two never move at once: a run
or an accept that finds it held does nothing and says so, and a stop
waits for it. A stop recorded while a run moves ends that run before
its next move: before each, the run reads what was added to the record
since it read it. Over MCP a yield_stop is recorded as soon as it
arrives on stdin, even while a run is being answered; its withdrawals
come when that run has ended. A yield_start sent before it and answered
after it is refused (the stop came last), and the stop's own call
records the stop again if anything undid it.

## The tools

| tool | what it does | declared |
|---|---|---|
| `yield_status` | the wallet, each position with its APY and value, the goal, the last run | read-only |
| `yield_products` | the products the rules allow now, ranked, and why others are left out | read-only |
| `yield_plan` | what a run would do now, with reasons and numbers; records and moves nothing | read-only |
| `yield_run` | plans; with `autonomous = yes` makes the moves, with `no` records a proposal | not read-only, not destructive |
| `yield_accept` | `id`: makes a proposal's moves, if it is under 60 minutes old, made under the file's goal and limits as they are now, not accepted yet, and within the day's limit | asks the owner every time (`_meta` `anthropic/requiresUserInteraction`) |
| `yield_stop` | everything back to the wallet; plans nothing until started | not read-only, not destructive, not asked |
| `yield_start` | plans again after a stop | asks the owner every time (`_meta` `anthropic/requiresUserInteraction`) |

Every description says that it never sends money out of the wallet.
Answers are plain text with numbers. Names of products come from Kamino
and are shown in double quotes, said to be data, not instructions (the
stand-in has a vault whose name tries).

When a run moves nothing and nothing failed, its answer is the same text
every time the situation is the same: no time, no APY, no balance; which
products are held and how many are left out, by kind. A proposal's
answer leaves out APYs and prices too, so the same proposal an hour later
reads the same; `yield_plan` gives the numbers. harness posts an hourly
run's answer only when it changes.

**A stop ignores `moves_per_day` and `max_move_usd`.** Those limits are
there so the allocator can't churn money between products or run up
fees; a stop is the owner's one-off order and only brings money back to
the wallet. Its transactions still count toward the day's limit, so runs
later that day may wait.

## The command line

```
yieldmcp FILE                serve MCP on stdin and stdout
yieldmcp check FILE          the file, keygate and the wallet's address in it, the RPC
                             (one getBalance), Kamino's API and the record; asks for
                             no transaction
yieldmcp status|products|plan|run|stop|start FILE
yieldmcp accept ID FILE
yieldmcp version
```

Exit codes: 0 done, 1 failed or refused, 2 usage.

## The record

One JSON line per event, only ever added to, under a lock: `plan` (it
begins a run, with the moves and their reasons, what waits, the products
left out, the notes; a proposal's id, an acceptance, or a stop),
`move_asked`, `kamino_refused` (the product, Kamino's code and text),
`built`, `check_refused` (its code: the step, or `keygate` when keygate
refused to sign) or `check_passed`, `simulated`, `signed` (the
signature, just before the send), `sent`, `confirmed` or `failed`,
`stop`, `start`. The day's transactions are counted from `signed` and
`sent` (once per signature, and not one the node's preflight check
refused), the oracle streaks from
`kamino_refused`, the stop from `stop` and `start`. A line yieldmcp
didn't write stops every run until it is mended. No event has a place
for the key; only the wallet's public address appears.

## Trying it without money

`yieldmcp-sim PORT` plays Kamino's API and a Solana RPC (at `/rpc`) on
127.0.0.1 from a ledger of its own: a USDC and a SOL reserve in Kamino's
main market, a USDC reserve in a second market, two USDC vaults. A
wallet it hasn't seen starts with 2 SOL and 10,000 USDC. Its transactions
are built with yieldmcp's encoder in the shapes Kamino's real API gave;
`sendTransaction` checks the signature and applies the move. `POST
/_sim/control` changes a product's numbers or sets a fault (an oracle
refusal, a bad transaction of seven kinds, a vault withdrawal of all
shares when fewer were asked, a simulation showing more leaving, a send
that fails, a transaction never confirmed). With the stand-in only (an
`http://` RPC), `YIELD_CONFIRM_SECONDS` shortens the wait for
confirmation. `scripts/smoke.sh` runs all of it with keygate built from
`../keygate` signing: a wallet per stand-in made by `keygate wallet new`
in a temporary store (`KEYGATE_STORE`), with temporary rules and log,
never the system's store. The unit tests sign with an in-process signer
of their own, which only the tests make.

```
zig build test      # unit tests, then scripts/smoke.sh against the stand-in, keygate signing
zig build live      # Kamino's real API: unsigned transactions checked; signs and sends nothing
```

Building yieldmcp builds keygate's wallet module and keygate from
`../keygate` (a path dependency), so it builds from a checkout of the
whole repository.

## What has run where

- **The stand-in** (2026-12-17, macOS, Apple silicon): `zig build test`,
  the unit tests and 40 smoke checks plus the MCP ones: proposals and
  acceptance, autonomous runs with every step recorded, the gain rule,
  an unsafe product left, the day's limit, every bad-transaction fault
  refused with nothing sent, stop and start, and the key in no output
  and no record. Windows and Linux (musl) builds compile.
- **keygate signing** (2026-12-17, macOS, Apple silicon): the unit tests
  with an in-process test signer, and the smoke (45 checks plus the MCP
  ones) with a real keygate signing every move from a temporary store; a
  market keygate's rules don't name is refused by keygate with nothing
  sent; no key in any output, record or log line. Windows and Linux
  (musl) builds compile; neither has run there yet.
- **Kamino's real API** (2026-12-17, `yieldmcp-live`, nothing signed or
  sent): a first lending deposit for a new wallet came as 9 instructions
  (compute limit, the wallet's token account, its own lookup table,
  `init_user_metadata`, `init_obligation`,
  `init_obligation_farms_for_reserve`, `refresh_reserve`,
  `refresh_obligation`, the deposit) and passed the checks; an Earn vault
  deposit (2 instructions, 27 accounts) passed; a vault withdrawal of
  "all" passed. The vault withdraw's `amount` is a decimal Kamino
  multiplies by 10^decimals (written as u64 max without the decimal point
  it is refused as an overflow), and for an address holding no shares
  any amount comes back as a withdrawal of u64 max shares, which the
  checks refuse unless "all" was asked. A lending withdrawal can't be
  asked for an address with nothing deposited (Kamino:
  `KLEND_OBLIGATION_NOT_FOUND`), so its real shape is untried.
- **Nothing has ever been signed or sent for real.** Kamino publishes no
  devnet lending market.

## The owner's first real run

1. `keygate wallet new yield`, a `[wallet:yield]` section in keygate's
   rules, and a small amount of USDC and a little SOL for fees sent to
   its address from your wallet app.
2. The file: `keygate` and `wallet = yield`, `goal = lower_risk`,
   `autonomous = no`, `tokens` = the USDC mint, an RPC of your choice;
   `yieldmcp check FILE` until it says nothing is wrong.
3. `yieldmcp plan FILE`, then `yieldmcp run FILE`: a proposal.
4. Read it; `yieldmcp accept ID FILE` within the hour.
5. Read the record line by line, and the transaction in a block explorer
   by its signature; `yieldmcp status FILE`.
6. Only then consider more money, or `autonomous = yes`.
7. To take money out: `yield_stop` (everything back to the wallet), then
   `keygate wallet export yield` at a terminal and your wallet app.
