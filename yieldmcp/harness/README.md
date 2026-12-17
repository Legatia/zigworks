# yieldmcp with harness

What makes yieldmcp a job harness does for you: the server in `mcp.ini`,
the wallet's key in harness's key store, one run every hour with no model
call, and the rules that let that run go while a proposal still needs your
yes.

```
harness/
  mcp.ini          the server: yieldmcp with your yield file, the key from the key store
  rules            what may run unasked: the hourly run, and stop and start in a chat
  triggers.ini     the hourly run
```

## Setting it up

1. **A wallet of its own.** Make a new Solana wallet in your wallet app
   for this alone, and move into it only what yieldmcp may manage, plus
   a little SOL for fees (`keep_sol`, 0.05 by default, is never put to
   work). What it can lose is what is in that wallet.
2. **The key**, into harness's key store, never into a file:
   `harness secret add yield-wallet` (it asks for the wallet's secret
   key, as your wallet app exports it, and doesn't show it). Your
   wallet app keeps the same key: taking money out is done there.
3. **The yield file.** Copy `examples/yield.ini` into a folder of yours
   and set `goal`, `tokens`, `rpc` and `log` as the yieldmcp README says.
   Keep `autonomous = no` for the first days.
4. **Check it:** `YIELD_KEY=… yieldmcp check yield.ini` reads the file,
   the wallet, the RPC and Kamino, and says what is wrong. (Through
   harness: ask for the money status in the chat.)
5. **The server.** Add `mcp.ini`'s section to the `mcp.ini` in your data
   folder, with the paths to `yieldmcp` and your yield file. The section's
   name must stay `money`.
6. **The rules and the hourly run.** Add `rules` and `triggers.ini` here
   to yours, then `/reload`.
7. `harness trigger run money-run` runs it once now. A trigger's first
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
  is asked**, and helpers, other agents reaching harness's tools, voices
  in the house and schedules are allowed none of these without a
  question.
- **Nothing sends money out of the wallet.** yieldmcp has no tool, no
  command and no code that does, and its checks refuse any transaction
  that would. You take money out with your own wallet app.
- **The goal, the tokens and the limits** are in the yield file, which
  only you edit. Nothing in a chat changes them.
