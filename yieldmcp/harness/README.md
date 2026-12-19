# yieldmcp with harness

What makes yieldmcp a job harness does for you: the server in `mcp.ini`,
one run every hour with no model call, and the rules that let that run go
while a proposal still needs your yes. The wallet's key is keygate's, not
harness's or yieldmcp's: keygate makes it, keeps it, and signs each
transaction after checking it itself.

```
harness/
  mcp.ini          the server: yieldmcp with your yield file (no secret)
  rules            what may run unasked: the hourly run, and stop and start in a chat
  triggers.ini     the hourly run
```

## Setting it up

1. **The wallet.** `keygate wallet new yield` makes a new Solana key,
   keeps it in the system's store (the macOS Keychain, the Windows
   Credential Manager, a file only you can read on Linux) and prints its
   address. The key has never been anywhere else, and no command shows
   it except `keygate wallet export`, at a terminal.
2. **What keygate may sign.** Add a `[wallet:yield]` section to
   keygate's rules file (keygate's README, Wallets): `chain = solana`
   and the `rpc` keygate checks transactions with. By default it signs
   deposits to Kamino's main lending market, withdrawals from anywhere,
   and up to 8 signatures a day; it signs no Earn vault deposit unless
   `vaults` lists the vault (anyone can make a vault). With
   `goal = higher_yield` or `vaults = yes` in the yield file, list the
   vaults you have chosen:

   ```ini
   [wallet:yield]
   chain = solana
   rpc = https://api.mainnet-beta.solana.com
   vaults = <the address of each Earn vault you allow>
   ```
3. **Fund it** from your wallet app: send to the address from step 1
   only what yieldmcp may manage, plus a little SOL for fees (`keep_sol`,
   0.05 by default, is never put to work). What it can lose is what is
   in that wallet.
4. **The yield file.** Copy `examples/yield.ini` into a folder of yours
   and set `keygate` (the path to keygate) and `wallet = yield` in
   `[wallet]`, and `goal`, `tokens`, `rpc` and `log` as the yieldmcp
   README says. Keep `autonomous = no` for the first days.
5. **Check it:** `yieldmcp check yield.ini` asks keygate for the wallet's
   address and reads the file, the RPC and Kamino, and says what is
   wrong. (Through harness: ask for the money status in the chat.)
6. **The server.** Add `mcp.ini`'s section to the `mcp.ini` in your data
   folder, with the paths to `yieldmcp` and your yield file. The section's
   name must stay `money`.
7. **The rules and the hourly run.** Add `rules` and `triggers.ini` here
   to yours, then `/reload`.
8. `harness trigger run money-run` runs it once now. A trigger's first
   poll only marks what it sees, so the first hour's answer is not
   posted: run it once by hand and read what it says.

## What may run unasked, and what may not

- **The hourly run** (`[trigger:money-run]`) calls `yield_run` with no
  model. With `autonomous = no` it only proposes; with `autonomous = yes`
  it moves money between the wallet and the Kamino products the file
  allows, within its limits. You hear from it only when its answer
  changes: a move, a proposal, a refusal or a failure.
- **Accepting a proposal** (`yield_accept`) is asked every time, in the
  chat, whatever the rules say, and a schedule may never call it.
- **A run and a stop** go unasked in runs you start (`[owner]`), so that
  "stop the money" is done at once. A stop brings everything back to the
  wallet and plans nothing until you start it again. **Starting it again
  is asked every time**, in the chat, whatever the rules say, and helpers, other agents reaching harness's tools, voices
  in the house and schedules are allowed none of these without a
  question.
- **Nothing sends money out of the wallet.** yieldmcp has no tool, no
  command and no code that does, and its checks refuse any transaction
  that would; keygate runs the same checks before it signs and refuses
  too.
- **Taking money out** is yours: `keygate wallet export yield`, at a
  terminal, prints the key once in the form wallet apps import (anyone
  who sees it can take the wallet's money); import it into your wallet
  app and send from there. A stop (`yield_stop`) first brings everything
  in Kamino back to the wallet.
- **The goal, the tokens and the limits** are in the yield file, which
  only you edit. Nothing in a chat changes them.
