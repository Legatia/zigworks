# harness basket: strategies (draft)

Status: sketch, 2026-12-01. Nothing built. Goes with
`2026-12-01-harness-basket-design.md` (the wallet, limits and checks) and
replaces its section "Two kinds of trade".

No model call sits in the path that decides a trade. Every strategy is a
rule in code with numbers in `basket.ini`.

## What the data says (first look, 2026-12-01)

Hourly candles from GeckoTerminal's public API, the deepest USDC pool of
each token on Solana, May to 1 Dec 2026 (about 5,000 candles each). This
is a first look, without trading costs, on small samples.

| Token | Deepest pool | Weekend moves over 1% | Following the move until Monday 11:00 ET | Weeknight moves over 1% | Following them |
|---|---|---|---|---|---|
| NVDAx | $2.5M | 15 | +1.42% on average, right 9 times | 27 | +0.35%, right 17 times |
| TSLAx | $2.4M | 10 | +1.15%, right 5 times | 23 | +0.46%, right 15 times |
| QQQx | $2.3M | 12 | +0.49%, right 10 times | 8 | +0.12%, right 5 times |
| SPYx | $2.0M | 3 | -0.07%, right 1 time | 4 | -0.45%, right 0 times |

"Weekend move": Friday 20:00 ET to Monday 04:00 ET. "Weeknight move":
20:00 ET to 04:00 ET. "Following": buy if it rose, be out if it fell,
until 11:00 ET.

- **Off-hours moves tend to continue into the open** for the single
  stocks, most at weekends. A likely reason: with the stock market shut,
  the pools only partly price the news, and the real market finishes the
  move. Fading these moves loses.
- **The samples are small** (10 to 15 weekends per token). This is a
  lead to test properly, not a result.
- **Sudden dips that recover within the hour are no more common off
  hours** than in market hours (about 1% of hours either way).
- **Other issuers have no pools on Solana worth trading:** Ondo's Apple
  token had $303 of liquidity. Trading the gap between issuers is out.
- **AAPLx is thin** ($0.3M in its deepest pool); the four above are the
  tradable ones.

## The strategies

### S1. The basket (base)

- Target weights, scaled so that a calmer token gets more and a wilder
  one less (each token's weight divided by its 30-day volatility, then
  capped).
- Rebalance only when a token is outside its band, and only back to the
  band's edge. That keeps the number of trades, and their cost, low.
- This is the benchmark the other strategies have to beat.

### S2. Off-hours drift (the lead from the data)

- At 04:00 ET, when pre-market trading starts, look at each single
  stock's move since 20:00 ET (or since Friday 20:00 ET on a Monday).
- Over the threshold and up: add to it, up to the drift budget. Sell the
  added part at 11:00 ET.
- Over the threshold and down: move part of the holding to USDC, and buy
  it back at 11:00 ET.
- Index tokens (SPYx, QQQx) are left out unless the full test says
  otherwise.

### S3. Trend guard

- A token under its N-day average price is held at half weight, and the
  rest waits in USDC. It comes back when the price is over the average
  again.
- It is there to make falls smaller, not to earn more. Whether it does
  on this history is for the test to say.

### S4. Exits

- **Trailing stop:** N% under the highest price since buying. It counts
  only when the middle price of the token's three deepest pools has been
  under the level for M minutes, so one thin pool can't trigger it.
- **Take profit in steps:** sell a third at each of three levels.
- **After a stop:** no buying that token back for a set time.

### S5. Execution

- Every swap goes through Jupiter, which already picks the best pools.
- The quote must be within N% of CoinGecko's price, or there is no trade.
- An order over a set share of the pool is split over several minutes.
- Rebalancing waits for US market hours, when the pools are deepest and
  closest to the share price. S2 and stops trade at once.

## Proving it in two weeks

1. **`harness basket backtest`:** runs the same strategy code over
   CoinGecko's history (minute candles of the pools), with swap fees,
   price impact and slippage taken off. It prints each strategy against
   plain buy-and-hold: return, largest fall, number of trades, cost.
   A strategy that doesn't beat S1 after costs is switched off, and the
   README says so.
2. **Half the history is kept back.** Thresholds are chosen on the first
   half and reported on the second, so the numbers aren't fitted to the
   past.
3. **Paper mode from day one:** the real price stream, real Jupiter
   quotes, no signing. Every decision is logged with its reason.
4. **A small real wallet,** started and funded by the owner, for the
   last week.
5. **The demo:** the backtest table, the paper log, and the real
   wallet's transactions, side by side.

## Where a model does real work (never in a trade)

- **The lab:** you say "try the drift rule with a 2% threshold and only
  on Mondays". The model writes the variant as settings, runs the
  backtest tool and reports the table. It can't change the live
  settings; you adopt a variant at the terminal.
- **The weekly note:** what was traded and why, what each strategy
  earned or cost against buy-and-hold, each figure from the log.

## What CoinGecko is used for

- Pool candles and trades (history for the backtest, live prices over
  WebSocket).
- The tokenized-stock endpoints: each token's venues and prices.
- Pool liquidity, for sizing and the checks before a swap.
- The wallet's balances and P&L, for the reports.

## After the first backtest (2026-12-01)

`basket/` 0.1.0 runs S1 to S4 (without the take-profit steps) over the
hourly candles, with costs. Its README has the table. In short: the
trailing stop lost money, the trend rule made falls smaller but cost
return, the drift rule on every night cost more than it earned, and the
drift rule on weekends only was ahead of the basket over the whole
history but not in both halves. Nothing is proven yet.

## Perps: long and short (2026-12-02)

The owner's call: trade perps, with rules for both sides. `basket/`
0.2.0 reads a perp file and runs them on a perp venue's own candles.

- **Venues on Solana** (from CoinGecko's derivatives endpoints): GMX on
  Solana, Pacifica and Phoenix list stock markets (NVDA, TSLA, QQQ, an
  S&P 500 market) beside crypto. The stock markets are small: NVDA has
  about $1.3M of open interest on Phoenix and $0.2M on Pacifica.
- **History:** Pacifica's public API gives hourly candles back to each
  market's start (BTC June 2025, NVDA December 2025).
- **P1. Trend, long and short:** over the average price long, under it
  short. On BTC, ETH and SOL over 18 months it earned in both halves and
  at 20, 40 and 80 days, nearly all on the short side of a falling
  market. On NVDA and TSLA it lost.
- **P2. Off-hours drift on stock perps:** S2 with a real short. The long
  side was ahead in both halves, but three trades made almost all of
  it. The short side lost in the first half.
- **P3. Strong/weak pair:** long the strongest market, short the
  weakest, weekly. Mixed; nothing to build on yet.

The tables are in `basket/README.md`. What follows from them: the trend
rule on crypto perps is the one result that held across halves and
settings, and it is a result about a falling market.

## A more realistic test (2026-12-02, `basket/` 0.3.0)

The simulation now charges what the venue charges: its taker fee
(0.040%), slippage, funding payment by payment from its history, and
liquidation under its maintenance margin at each hour's worst price.
It also runs the same markets on six years of another venue's history,
and tests whether the trend rule's setting could have been picked in
advance.

- **P1 over six years:** every length of average from 10 to 160 days
  ended ahead, by between +27% and +1,540%, each with losing years and
  falls of 54% to 85% from a high.
- **Picking the length from the last six months lost 45%.** The best
  setting can't be known in advance; the 40-day figure is hindsight.
- **Funding cost more than fees,** and a perp held long was liquidated
  in 2022.
- **What this means for the design:** a trend rule on crypto perps has
  earned over a long history, but only for an account that sizes its
  positions far under 1x and can sit through bad years. Position size
  by volatility, and a limit on the account's fall, are the next things
  to test, before any paper trading counts as evidence.

## Not checked yet

- The numbers above with costs, on minute data, and on the kept-back
  half.
- How far back CoinGecko's minute candles go on the Analyst plan.
- Jupiter's price impact for these tokens at different sizes and hours.
- Whether S2 still works when traded at the size of a real wallet.
- The trend rule in a rising or a sideways market (the history has
  neither), and with funding as it really was, hour by hour.
- The perp venues' real fees, and liquidations inside an hour.
