# basket

Trading rules for tokenized stocks and for perp markets on Solana, tried
on past prices before they trade anything.

This version (0.3.0) is the backtester. It only reads prices and prints a
comparison. It holds no key, signs nothing and trades nothing. Paper
trading and a wallet come later (see
`docs/superpowers/specs/2026-12-01-harness-basket-design.md`).

It reads two kinds of file:

- **a basket of tokens** (spot): hold, rebalance, and rules that move
  part of the basket to USDC. It can't be short.
- **a set of perp markets** (a file with a `[perp]` section): long and
  short, with fees and funding. See "Perp markets" below.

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

## Perp markets

```
basket fetch examples/perps/crypto.ini     # hourly candles and funding from the venue
basket backtest examples/perps/crypto.ini  # each rule against holding long
```

`fetch` reads the venue's public API (no key) and writes `NAME.csv` and
`NAME.funding.csv` for each market:

- **`venue = pacifica`:** a perp venue on Solana. Candles and hourly
  funding back to each market's first hour (BTC: June 2025).
- **`venue = binance`:** Binance's futures API, for six years of the
  same markets, to see a rule in rising, falling and sideways years.
  It is a second source of history, not where anything would trade.

Which Solana venues list which markets, with their open interest and
funding, is in CoinGecko's derivatives endpoints
(`/derivatives/exchanges/{id}`).

```
[perp]
venue = pacifica
start = 10000
fee_bps = 4          ; the venue's taker fee, first tier (0.040%)
slippage_bps = 2     ; added to the fee: half the spread and the book's depth
funding_apr = 0.11   ; used only for hours with no funding history
max_leverage = 2     ; all positions together, as a multiple of the account
deadband = 0.03      ; a position this close to its target is left
weekends = yes       ; crypto: the rules decide on every day

[trend]
days = 40

[walk]               ; the trend rule with its days picked as it goes
lookback_days = 180  ; from how the candidates did over this stretch
every_days = 30      ; picked again this often

[drift]              ; as above; `add` is the position's size
on = no

[pair]
days = 20            ; the stretch the markets are ranked over
size = 0.5           ; each side, as a share of the account

[market BTC]
weight = 0.3333      ; the position's size when a rule is in it
symbol = BTC         ; the venue's name for the market
max_leverage = 50    ; the venue's limit: sets the maintenance margin
liquidity = 0        ; 0: no price impact beyond the slippage
```

What a run counts:

- **Fee and slippage** on every change of a position. An order under
  $10 isn't sent.
- **Funding as the venue charged it,** payment by payment, from the
  funding file. A long pays a positive rate and a short receives it.
- **Liquidation.** Each hour the account is valued at the hour's worst
  prices (a long at the low, a short at the high). Under the
  maintenance margin (half of 1/max_leverage of each position, as
  Pacifica defines it), everything is closed at those prices and the
  venue's fee comes off (0.75% of the positions, or 40% of the
  maintenance margin if that is more).
- **No hindsight in a decision:** made at an hour's close, traded at the
  next hour's open.

The rules:

- **hold long:** long every market at its weight, never traded again.
- **trend long/short:** each day at 15:00 New York, a market over its
  average price is long at its weight, one under it is short. "Long
  only" and "short only" leave the other side empty.
- **trend, days picked:** the same rule, but every month it takes the
  average (10, 20, 40, 80 or 160 days) that did best over the six
  months before. This is the test of whether a good setting can be
  found in advance.
- **drift long/short:** stock markets only. At 04:00 New York, a market
  up more than the threshold since 20:00 is bought and one down more is
  shorted; both are closed at 11:00.
- **strong/weak pair:** each Monday, long the market that rose most over
  the stretch and short the one that rose least, the same size each.

### Results (2026-12-02)

All with $10,000, hourly, the costs above, real funding.

**Six years** (`examples/perps/crypto-long.ini`: BTC, ETH and SOL on
Binance futures, 14 Sep 2020 to 2 Dec 2026):

| | Return | Largest fall | Trades | Fees | Funding paid |
|---|---|---|---|---|---|
| hold long | -100% (liquidated in 2022) | -100% | 3 | $6 | $50,086 |
| trend long/short, 40 days | +1,540% | -71.73% | 1,250 | $11,962 | $24,652 |
| trend long only | +2,105% | -59.94% | 620 | $11,028 | $82,539 |
| trend short only | -32.28% | -74.76% | 1,087 | $596 | -$683 |
| trend, days picked | -45.09% | -84.77% | 1,323 | $1,795 | $3,270 |
| strong/weak pair | +151.41% | -53.12% | 625 | $3,274 | $4,621 |

The trend rule, long and short, year by year and by the length of its
average:

| Days | Whole | Largest fall | 2020 | 2021 | 2022 | 2023 | 2024 | 2025 | 2026 |
|---|---|---|---|---|---|---|---|---|---|
| 10 | +106% | -54% | -11% | +65% | +19% | +46% | -24% | -47% | +4% |
| 20 | +228% | -69% | +35% | +135% | +25% | +19% | +20% | -24% | +29% |
| 40 | +1,540% | -72% | +17% | +279% | -16% | +65% | +6% | +40% | +79% |
| 80 | +46% | -82% | +30% | +140% | -5% | -18% | -27% | +35% | +52% |
| 160 | +27% | -69% | 0% | +34% | +76% | -9% | -2% | -10% | +38% |
| picked as it goes | -45% | -85% | 0% | +37% | -48% | +1% | -36% | +6% | +13% |

- **Every fixed length ended ahead, but by very different amounts,** and
  each had losing years. The 40-day result is the best of five, seen
  afterwards.
- **Picking the length as it goes lost money.** The rule that did best
  over the last six months was not the one that did best next. So the
  40-day figure is not something that could have been chosen in advance.
- **The falls are too large to live with:** between 54% and 85% from a
  high, at positions no larger than the account. A real account would
  need much smaller positions.
- **Most of the gain was the long side in 2021 and 2023.** Short only
  lost over the six years; it earned in 2022, 2025 and 2026.
- **Funding is a larger cost than fees.** Counting it as charged took
  the 40-day result from +3,011% to +1,540%.
- **Holding a perp long is not holding the coin:** it grew tenfold in
  2021 and was liquidated in 2022 after paying $50,086 of funding.

**The Solana venue, 18 months** (`examples/perps/crypto.ini`: Pacifica,
10 Jun 2025 to 2 Dec 2026, a falling market):

| | Return | Largest fall | Trades | First half | Second half |
|---|---|---|---|---|---|
| hold long | -54.44% | -70.48% | 3 | -43.37% | -17.23% |
| trend long/short | +84.21% | -29.83% | 265 | +21.03% | +49.72% |
| trend long only | +2.16% | -31.28% | 110 | -14.01% | +18.81% |
| trend short only | +78.67% | -25.06% | 253 | +40.42% | +25.17% |
| trend, days picked | +15.70% | -39.44% | 195 | +17.77% | -3.65% |
| strong/weak pair | +11.29% | -19.05% | 139 | +12.29% | -1.10% |

It agrees with the same months of the six-year run: the rule earned by
being short while prices fell.

**Stock perps** (`examples/perps/stocks.ini`: NVDA and TSLA on
Pacifica, 15 Jan to 2 Dec 2026):

| | Return | Largest fall | Trades | First half | Second half |
|---|---|---|---|---|---|
| hold long | -12.25% | -39.62% | 2 | +0.59% | -11.41% |
| trend long/short | -25.70% | -41.92% | 85 | +3.54% | -29.77% |
| trend, days picked | -24.80% | -38.44% | 54 | | |
| drift long/short | +9.94% | -12.71% | 195 | -3.85% | +14.25% |
| drift long only | +15.58% | -7.06% | 102 | +5.74% | +9.40% |
| strong/weak pair | +4.70% | -18.77% | 56 | -10.88% | +10.80% |

- **The trend rule lost** on these two stocks.
- **The drift rule, long side only, was ahead in both halves.** But
  three of its 51 trades made almost all of it (the largest: +24% on
  23 Nov, when NVDA jumped before the open). Without those three, the
  rest add up to about +2%. That is too few trades to call it a rule.

### What the simulation still leaves out

- **Fills at the next hour's open.** A real order is filled some seconds
  after the decision, at the book's price then.
- **Slippage is one number** (2 bps), from one look at the order book
  (0.03% for $5,000 of NVDA at 04:16 New York on 2 Dec). In a fast
  market it is more.
- **Liquidation is all at once** at the hour's worst prices, as if every
  market hit its worst at the same moment. The venue closes in steps and
  may leave part of a position; the test is the harsher of the two.
- **The six-year history is another venue's.** Its prices follow the
  same coins, but its funding is its own, paid every eight hours.
- **A venue that stops,** a wrong oracle price, a bug in a program: none
  of that is in past candles.
- **The stock markets are small:** about $0.2M of open interest each,
  $10,000 an hour traded in NVDA.

## Tests

`zig build test`: the unit tests, then `scripts/smoke.sh` (the command
line against candle files it makes; no network).
