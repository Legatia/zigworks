# yieldmcp: the money persona's hands, on Kamino

Written on 2026-12-17 by the Mac session. The owner's words that day:
"Build the kamino management. The harness should just manage autonomously
whatever amount of money is in its control to either max profit or
minimise risk with lower profits." This builds on the Windows session's
note `2026-12-17-harness-money-persona-design.md` and changes one of the
owner's decisions there (approval by default) as the owner said.

Every **Call** below is the Mac session's decision, for the owner to
overrule. Facts about Kamino and Solana are from their own sources, read
on 2026-12-17; they are listed at the end with where each came from.

## Intent

A wallet of the persona's own holds some of the owner's money on Solana.
yieldmcp keeps that money in Kamino's lending and Earn products, moving it
between them when a rule in code says the move is worth it, and out of one
when a rule says it has become unsafe. The owner chooses a goal (more
yield, or less risk) and the tokens it may hold; the rest is done without
a question, inside limits the model cannot change, and every move is in a
record with its reasons and its transaction.

## What it may and may not do

**Call 1: what "autonomous" covers.** Without asking: deposit a token from
the wallet into an allowed Kamino product, withdraw it back to the
wallet, and move it from one allowed product to another (a withdraw then
a deposit). Never: changing the goal or the limits (the file is the
owner's), and anything else.

**Call 1a (added while building): yieldmcp has no way to send money out
of the wallet at all.** No tool, no command, no code path builds a
transfer to another address; the checks refuse any. The owner takes money
out with their own wallet app, which holds the same key. This removes the
one action whose mistake could not be undone by withdrawing again.

**Call 2: no trading, no borrowing, no leverage, in either goal.** A
token is only ever moved between the wallet and Kamino products for the
same token: USDC stays USDC. No swaps (the owner's first decision), no
borrowing, no Multiply. "Max profit" therefore means the best yield
among plain supply and Earn vaults, not leverage. Multiply can lose a
position to liquidation in a way plain supply cannot; adding it is a
decision for the owner, later, as a third goal.

**Call 3: decisions are made by code, not by the model.** The plan comes
from a deterministic allocator in yieldmcp, which can be tested and
replayed. The model's part is to explain the plan and the record to the
owner, answer questions, and run the owner's commands. A model can be
talked into things by what it reads; the allocator only reads numbers.

**Call 4: approval stays possible.** `autonomous = no` in the file (the
default when the line is missing) makes yieldmcp plan and wait: each plan
is a proposal the owner accepts in harness, asked every time.
`autonomous = yes` is the owner's word of 2026-12-17.

## The two goals

The owner sets `goal = higher_yield` or `goal = lower_risk` and the
tokens the wallet may hold (`tokens = USDC, SOL`, by mint address in the
file). For each token the allocator picks among Kamino products for that
token:

| | lower_risk | higher_yield |
|---|---|---|
| Products | supply in Kamino's main lending market; Earn vaults only if `vaults = yes` | supply in any listed market; Earn vaults |
| Spread | at most 50% of a token in one product (with two or more products) | up to 100% in the best one |
| Product size | at least USD 50M supplied | at least USD 5M |
| Utilization of a reserve | leave above 90%, enter only below 80% | leave above 97%, enter only below 92% |
| Vault buffer | at least 5% of a vault available for instant withdrawal | at least 2% |
| Yield used to rank | the 30-day APY where there is one, else the current | the 7-day APY, else the current |

**Call 5: these numbers are starting values, in the file, the owner's to
change.** They are not advice about where money should go; they are the
rules the owner sets the program to follow. The file may also name
products explicitly (`only =`, `never =`), which wins over the rules.

### When it moves

- **Better yield:** a move is made only when the expected extra interest
  over `horizon_days` (7) exceeds the cost of the move (transaction fees
  and any vault fee) by `min_gain_usd` (1.00) and by `min_gain_share`
  (10%) of the expected interest. This stops it moving money back and
  forth for cents.
- **Unsafe:** a product is left, whatever the yield, when it breaks its
  goal's limits (utilization, size, buffer), when its APY is below zero,
  when Kamino's API stops listing it, or when its reserve's oracle is
  refused by the API (`ORACLE_*` errors) three runs in a row.
- **Limits on moves:** at most `moves_per_day` (4) transactions, at most
  `max_move_usd` per move (no limit unless set), and at least
  `keep_sol` (0.05 SOL) left in the wallet for fees, never deposited.
- **Stop:** `yield_stop` withdraws everything to the wallet and sets
  yieldmcp to plan nothing until the owner starts it again. The owner's
  harness command `/money stop` calls it.

## How a move is made safely

**Call 6: Kamino's API builds each transaction; yieldmcp trusts none of
it.** Kamino's API returns an unsigned transaction for each deposit and
withdraw (`POST /ktx/klend/deposit`, `/ktx/klend/withdraw`,
`/ktx/kvault/deposit`, `/ktx/kvault/withdraw`). Before signing,
yieldmcp:

1. **Decodes it** (a version 0 message), loads the address lookup tables
   it names over RPC, and resolves every account.
2. **Checks every instruction** against a list in code:
   - the fee payer and the only signer is the wallet;
   - the programs called are only: Kamino Lending, Kamino Earn vaults,
     Compute Budget, Token, Token-2022, Associated Token Account, and
     System; anything else refuses the whole transaction;
   - Kamino Lending: only the deposit and withdraw instructions (the v2
     pair), the refresh, `init_obligation`, `init_user_metadata` and
     farm-refresh instructions, by their 8-byte discriminators, on the
     market and reserve that were asked for;
   - Earn vaults: only `deposit`, `withdraw`, `withdraw_from_available`,
     on the vault that was asked for;
   - Token: no `Transfer`, `Approve` or `SetAuthority`; `CloseAccount`
     only back to the wallet; System: no transfer but to the wallet's own
     token account (wrapping SOL), no account creation above a rent cap;
   - a compute-unit price no higher than `max_priority_lamports`.
3. **Simulates it** over RPC and reads the token balances before and
   after: only the token being moved may leave the wallet, by no more
   than the amount asked, and the wallet's SOL may fall by no more than
   the fees and rent cap.
4. **Signs** it with the wallet's key (Ed25519, over the serialized
   message), sends it, and waits until it is confirmed or its blockhash
   has expired; an expired one is built again, once.

A transaction that fails any check is not signed; the refusal and the
reason go into the record, and the run stops there.

**What the real API showed (2026-12-17, `yieldmcp-live`, nothing signed
or sent):** a first lending deposit for a new wallet is 9 instructions:
compute limit, the wallet's token account, the wallet's own address
lookup table (created), `init_user_metadata`, `init_obligation`,
`init_obligation_farms_for_reserve`, `refresh_reserve`,
`refresh_obligation`, and the deposit; it passes the checks. An Earn
vault deposit is 2 instructions with 27 accounts and passes. A vault
withdraw asked for an address holding no shares came back as "withdraw
all" (`u64` max shares) and was refused as more than asked; the run asks
for exactly the shares held when it means all.

**Call 7: the key.** *Replaced on 2026-12-17 by the keygate wallet note,
[2026-12-17-keygate-wallet-design.md](2026-12-17-keygate-wallet-design.md):
yieldmcp holds no key. keygate makes the wallet's key, keeps it in the
system's store and signs each transaction after running the same checks
itself; yieldmcp's file names keygate and the wallet, and `key_env` is
gone.* What this call said before: the wallet's secret key (base58, as
wallets export it, or a 32-byte seed) was a harness secret (`harness
secret add yield-wallet`), passed to yieldmcp in an environment variable
as harness passes every secret, never printed, logged or sent anywhere;
a key on the computer, not a hardware wallet.

## The record

Every run writes one line per plan, per check, per transaction and per
outcome to yieldmcp's log: the goal, the numbers the plan rested on, the
transaction's signature, what the simulation showed, and what came of it.
Never the key. harness's own signed log has the tool call and its answer.

## Tools

| Tool | What | Declared |
|---|---|---|
| `yield_status` | the wallet, each position with its APY and value, the goal, the last run | read-only |
| `yield_products` | the products the rules allow now, ranked, with why others are out | read-only (reads Kamino's API) |
| `yield_plan` | what a run would do now, with reasons; moves nothing | read-only |
| `yield_run` | plans and, with `autonomous = yes`, makes the moves | not read-only, not destructive |
| `yield_accept` | makes the moves of a proposal (with `autonomous = no`) | asks every time (the owner's approval) |
| `yield_stop` | everything back to the wallet; plans nothing until started | not read-only, not asked (it only brings money back) |
| `yield_start` | plans again after a stop | not read-only |

The CLI has the same commands (`yieldmcp status FILE` and so on), and
`yieldmcp check FILE`, which reads the file, the key's address, the RPC
and Kamino's API and says what is wrong.

## With harness

- `mcp.ini` runs yieldmcp with its file and the key's secret;
  `yield_accept` is a money tool there, asked every time.
- A workflow runs `yield_run` every hour with no model call; a daily
  summary (with a model) says what moved and why, and the week's yield.
- `/money` shows `yield_status`; `/money stop` calls `yield_stop`.

## How it is tested

**Call 8: no session signs or sends a real transaction.** The tests use
stand-ins: `yieldmcp-sim` plays Kamino's API and a Solana RPC. It builds
transactions with yieldmcp's own encoder in the account layouts of
Kamino's published IDLs, checks the signature, and applies the moves to
its own ledger. It also builds bad ones (a call to another program, a
token transfer out, a second signer, another market, a priority fee too
high, a simulation that moves more than asked) that yieldmcp must refuse.

One check reads the real thing without risk: `zig build live` asks
Kamino's API for its markets, reserves and vaults, and for an unsigned
deposit transaction for a freshly made address that holds nothing, then
runs the decoder and the checks on it. It signs nothing and sends
nothing. It shows whether Kamino's real transactions pass the checks.

Kamino publishes no devnet lending market, so the first real move is the
owner's: on mainnet, with a small amount, `goal = lower_risk`,
`autonomous = no`, one accepted proposal, then the record read.

## Not in this build

Other chains (BNB Chain's Venus and Lista Lending would be a second
venue behind the same interface), Multiply, swaps, Pendle or Exponent,
the wider watching across protocols, and a hardware signer.

## Sources (read 2026-12-17)

- Kamino program IDs: klend `KLend2g3cP87fffoy8q1mQqGKjrxjC8boSyAYavgmjD`,
  kvault `KvauGMspG5k6rtzrqqn7WNn3oZdyKqLKwK2XWQ8FLjd`, Kfarms
  `FarmsPZpWu9i7Kky8tPN37rs2TpmMrAZrC7S7vJa91Hr`, main market
  `7u3HeHxYDLhnCoErrtycNokbQYbWGzLs6JSDqGAv5PfF`:
  https://docs.kamino.com/build/resources/program-addresses.md,
  https://github.com/Kamino-Finance/klend, the deposit recipe
  https://docs.kamino.com/build/borrow/recipes/deposit-via-api.md.
- Kamino API (base `https://api.kamino.finance`, no key, rate-limited
  without a number): reserves `GET /kamino-market/{market}/reserves/metrics`;
  vaults `GET /kvaults/vaults`, `GET /kvaults/vaults/{pubkey}/metrics`;
  positions `GET /kvaults/users/{pubkey}/positions`,
  `GET /portfolio/{pubkey}`; transactions `POST /ktx/...` (amounts are
  decimal token amounts; `U64::MAX` withdraws all from a vault):
  pages under https://docs.kamino.com/build/api-reference/.
- Instruction account lists: the IDLs in
  https://github.com/Kamino-Finance/klend-sdk/tree/master/src/idl
  (klend 1.25.0, kvault 2.2.2); discriminators are
  `sha256("global:<snake_name>")[0..8]`
  (klend `libs/klend-interface/src/discriminators.rs`).
- Risks as Kamino states them: https://docs.kamino.com/products/lending-vaults/risks.md
  (withdrawals wait when a reserve is highly used; vaults keep a 5-10%
  buffer; curators allocate without governance; lenders absorb bad debt
  in proportion), https://docs.kamino.com/security/oracles.md.
- Solana wire format, lookup tables, PDAs, token layout, compute budget
  and RPC: anza-xyz/solana-sdk and the solana-com docs sources on GitHub
  (message `versions/v0/mod.rs`, prefix `0x80`; `short-vec/src/lib.rs`;
  lookup table header 56 bytes; `PACKET_DATA_SIZE` 1232; token account
  amount at offset 64; compute budget 2 = unit limit u32, 3 = unit price
  u64; `simulateTransaction` returns `preTokenBalances` and
  `postTokenBalances`).
