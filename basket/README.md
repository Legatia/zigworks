# basket

Trading rules for a basket of tokenized stocks on Solana, tried on past
prices before they trade anything.

This version (0.1.0) is the backtester. It only reads prices and prints a
comparison. It holds no key, signs nothing and trades nothing. Paper
trading and a wallet come later (see
`docs/superpowers/specs/2026-12-01-harness-basket-design.md`).

Nothing here is investment advice, and past prices say nothing certain
about future ones.

## Use

```
zig build                                  # Zig 0.17.1
basket check examples/stocks/basket.ini    # what the basket file holds
basket fetch examples/stocks/basket.ini    # hourly candles into examples/stocks/data/
basket backtest examples/stocks/basket.ini # each strategy against holding
```

`fetch` reads each token's pool from GeckoTerminal's public API: about
5,000 hours back, slowly (it waits between requests, and 20 seconds after
a "too many requests"). With `COINGECKO_KEY` in the environment it reads
CoinGecko's paid onchain API instead (not tried yet: no key at hand).
Candles are kept as `DIR/NAME.csv`; a later `fetch` adds to them.

## The basket file

```
[basket]
start = 10000       ; USD the test starts with
band = 0.05         ; how far a token's share may drift before a rebalance
fee_bps = 25        ; paid on every swap, in hundredths of a percent
vol_scale = yes     ; calmer tokens get more of the basket, wilder ones less
vol_days = 30

[drift]             ; the off-hours drift rule
on = yes
threshold = 0.01    ; the move since 20:00 New York that counts
add = 0.10          ; share of the basket bought after a rise
cut = 0.5           ; share of the holding moved to USDC after a fall
monday_only = no    ; yes: only the weekend's move

[trend]             ; half weight under the average price
on = yes
days = 20

[stop]              ; a trailing stop
on = yes
trail = 0.12
confirm_hours = 2   ; hours the price must stay under the level
cooldown_hours = 72 ; no buying back for this long

[token NVDAx]
weight = 0.20
pool = 49iMatQtoyabsYAQc8GafVq6aeBFVDxSRH44oiatyyw6
liquidity = 2460000 ; the pool's size in USD: larger trades move the price
drift = yes         ; whether the drift rule trades it
```

What the tokens' weights leave is kept in USDC.

## How a test runs

- Every strategy starts with the same money and buys the basket in the
  first hour.
- A decision is made at an hour's close from what was known then, and
  traded at the next hour's open.
- Every swap pays `fee_bps` and the price it moves (its size squared over
  the pool's size).
- The report shows the whole history, then each half alone, so a rule
  that only worked in one stretch shows.
- Market holidays are treated as trading days.

The rules:

- **hold:** buy once, never trade.
- **basket:** rebalance a token back to its band's edge when it leaves
  the band, in US market hours only.
- **drift:** at 04:00 New York on a weekday, a token up more than the
  threshold since 20:00 the trading day before is added to; one down
  more is partly moved to USDC. Both are undone at 11:00.
- **trend:** a token under its average price is held at half weight.
- **stop:** a token that stays under its trailing level is sold, and not
  bought back until the wait is over.

## First results (2026-12-01)

`examples/stocks/basket.ini`, 6 May to 1 Dec 2026, hourly, $10,000:

| | Return | Against holding | Largest fall | Trades | Cost |
|---|---|---|---|---|---|
| hold | -3.61% | | -19.71% | 4 | $30 |
| basket | -2.36% | +1.24% | -19.81% | 179 | $48 |
| basket + drift | -2.82% | +0.79% | -21.20% | 319 | $394 |
| basket + trend | -6.27% | -2.67% | -17.09% | 132 | $362 |
| basket + stop | -13.33% | -9.72% | -24.02% | 165 | $198 |
| all | -14.16% | -10.55% | -23.37% | 290 | $711 |

- **The trailing stop lost money** in both halves: it sold dips that
  came back.
- **The trend rule** made the largest fall smaller (-17% against -20%)
  and cost about 3 points of return.
- **The drift rule on every night** paid more in swap costs than it
  earned.
- **The drift rule on weekends only** (`monday_only = yes`) ended 1.5
  points ahead of the basket at a 1% threshold and 2 points ahead at 2%.
  It was behind the basket in the first half (by 1.0 and 0.1 points) and
  ahead in the second (by 2.3 and 1.9). That is not yet a proven rule:
  the two settings were tried after seeing the whole history, and seven
  months hold about 30 weekends.
- **The plain basket** was 1.2 points ahead of holding over the whole
  history, ahead in the first half and behind in the second.

Not checked: the real fee of these pools (25 bps is a guess), minute
candles, a longer history, and whether a real swap gets the price the
test assumes.

## Tests

`zig build test`: the unit tests, then `scripts/smoke.sh` (the command
line against candle files it makes; no network).
