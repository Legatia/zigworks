# harness basket: a tokenized-stock basket on Solana (draft)

Status: sketch, 2026-12-01, second version. Nothing built.

## What it is

harness runs a basket of tokenized stocks (for example 40% SPYx, 25%
AAPLx, 20% NVDAx, 15% USDC) from **a wallet of its own**, without asking
you. You fund that wallet with what you're willing to let it manage. It
trades on rules you set, reacts to sharp moves within limits, and reports
after each trade. You don't watch a screen.

The safety comes from limits enforced in harness's code, not from asking
you each time. A model, a persona, or a news item can't change a limit.

## Two kinds of trade

Replaced on 2026-12-01 by `2026-12-01-harness-basket-strategies.md`: no
model call decides a trade. The table below is the earlier idea.

| | Rule trades | News trades |
|---|---|---|
| What starts it | a price crossing a level: stop loss, take profit, drift outside the band | a sharp move plus news from sources you list |
| Who decides | harness's code, with no model call | the model, within the news budget |
| Speed | a price check every 30 s (WebSocket later); a trade in seconds | a model run first, about 10 to 30 s |
| What it may do | sell to the stop, take profit, rebalance to targets | **reduce risk:** sell or move to USDC, within the news budget; buying on news is off unless you switch it on |

Why buying on news is off by default:
- A model reading news is the easiest thing to fool. A fake post or an
  injected page could tell it to buy.
- Selling into USDC can lose at most what's already in the position.
- At the speed of a model run, it won't beat trading bots on news.

## The wallet

- `harness wallet new` makes a keypair and stores the secret key with
  harness's other secrets. It prints only the address. You send it funds.
- `harness wallet withdraw` sends everything to **your address**, which
  is set at the terminal only. The agent has no tool that sends anywhere
  else.
- `harness wallet export` shows the key at the terminal only, after a
  question. It's for when you move machines.
- `/basket stop` halts trading at once; `/basket` shows positions, P&L,
  limits and the last trades.

## Limits (code, `basket.ini`, yours only)

- **Mints:** only the tokens the basket names, and USDC. Anything else is
  never bought.
- **Size:** most per trade, most per day, and the news budget per day (say
  10% of the basket).
- **Price:** the Jupiter quote must be within N% of CoinGecko's price.
  Slippage up to N bps. A price older than N seconds counts as no price.
- **Liquidity:** the trade must be at most a set share of the pool, and
  the quote's price impact under the limit.
- **Market closed:** while US markets are closed, the token's price can
  drift from the share's and pools are thin. Smaller sizes, or no trades,
  your choice.
- **Loss stop:** the basket falls N% from its high, or N trades fail in a
  row: trading halts and you're told.

## Before signing (code)

harness gets the swap transaction from Jupiter's API, then:

1. reads it: the fee payer is the wallet, the programs are on the allowed
   list (Jupiter, Token, Associated Token, Compute Budget), and nothing
   else is touched;
2. simulates it on the RPC and checks the balance changes match the quote,
   within slippage;
3. only then signs it (Ed25519, Zig's standard library) and sends it.

A failure at any step drops the trade, logs the reason and tells you.

## Reports

- **After each trade:** what, why (the rule or the news, with its source),
  the price, the quote and the transaction link.
- **Daily:** positions, P&L, drift, and the limits used.
- Everything is in harness's log, so you can audit it later.

## What's in it

| Part | What |
|---|---|
| `src/solana.zig` | RPC calls (balances, simulate, send, status), reading a versioned transaction, Ed25519 signing |
| `src/basket.zig` | the price watch, the rules, the limits, the checks before signing, `/basket` |
| `harness wallet` | new, address, withdraw, export |
| CoinGecko MCP server | prices, category `xstocks-ecosystem`, pools; the model's news context (AI Coin Insights, trending) |
| `skills/basket-news` | how the model weighs a move and its news, what it may propose, and how to cite sources |
| `examples/basket` | `basket.ini`, `mcp.ini`, rules, triggers, a README |

## Testing

- **Devnet:** a devnet wallet, made-up stock tokens and a local stand-in
  for Jupiter. Stop loss, take profit, drift, the news budget, a refused
  transaction (wrong program, wrong payer, balance change off), a stale
  price, the loss stop.
- **Fakes:** `harness-fake` playing CoinGecko and Jupiter.
- **Mainnet:** only with your wallet, your funds and your start. Claude
  runs nothing there.

## Open points

- **Who can hold xStocks:** they aren't for US persons. Check the
  issuer's terms for your country.
- **Issuers:** xStocks only, or Ondo and the others Jupiter lists. Their
  backing differs.
- **Track:** the hackathon FAQ puts "a tool for trading or managing money"
  in Trading & Financial Markets.
- **CoinGecko key:** from the hackathon's free form (by 12 Dec), stored
  with `harness secret add coingecko`.
