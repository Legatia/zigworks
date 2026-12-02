# basket

Trading rules for tokenized stocks and for perp markets on Solana, tried
on past prices before they trade anything.

This version (0.2.0) is the backtester. It only reads prices and prints a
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
basket fetch examples/perps/crypto.ini     # hourly candles from the perp venue
basket backtest examples/perps/crypto.ini  # each rule against holding long
```

`fetch` reads Pacifica's public API (a perp venue on Solana; no key),
3,900 hours a request, back to the market's first hour. Which Solana
venues list which markets, with their open interest and funding, is in
CoinGecko's derivatives endpoints (`/derivatives/exchanges/{id}`).

```
[perp]
start = 10000
fee_bps = 5          ; paid on every change of a position
funding_apr = 0.11   ; what a long pays a year; a short receives it
max_leverage = 2     ; all positions together, as a multiple of the account
deadband = 0.03      ; a position this close to its target is left
weekends = yes       ; crypto: the rules decide on every day

[trend]
days = 40

[drift]              ; as above; `add` is the position's size
on = no

[pair]
days = 20            ; the stretch the markets are ranked over
size = 0.5           ; each side, as a share of the account

[market BTC]
weight = 0.3333      ; the position's size when a rule is in it
symbol = BTC         ; the venue's name for the market
liquidity = 0        ; 0: only the fee is counted
```

The rules:

- **hold long:** long every market at its weight, never traded again.
- **trend long/short:** each day at 15:00 New York, a market over its
  average price is long at its weight, one under it is short. "Long
  only" and "short only" leave the other side empty.
- **drift long/short:** stock markets only. At 04:00 New York, a market
  up more than the threshold since 20:00 is bought and one down more is
  shorted; both are closed at 11:00.
- **strong/weak pair:** each Monday, long the market that rose most over
  the stretch and short the one that rose least, the same size each.

A run whose account reaches zero ends there.

### Results (2026-12-02)

`examples/perps/crypto.ini`: BTC, ETH and SOL, 10 Jun 2025 to 2 Dec
2026, hourly, $10,000. Prices fell through most of it.

| | Return | Largest fall | Trades | First half | Second half |
|---|---|---|---|---|---|
| hold long | -59.85% | -74.48% | 3 | -45.98% | -22.16% |
| trend long/short | +89.28% | -29.38% | 264 | +24.67% | +49.40% |
| trend long only | -0.60% | -32.81% | 110 | -14.13% | +15.76% |
| trend short only | +87.94% | -23.26% | 253 | +44.84% | +27.69% |
| strong/weak pair | +12.81% | -18.45% | 138 | +13.75% | -1.13% |

- **The trend rule earned in both halves,** and with other settings too:
  +21.59% with a 20-day average, +58.03% with 80 days, +75.15% with the
  fee tripled to 15 bps.
- **Nearly all of it came from the short side.** The market fell 60%;
  a rule that can be short in a fall is what this shows. Long only, the
  same rule ended where it began. What it does in a rising or a
  sideways market, this history can't say.
- **It still fell 29% from a high** on the way.

`examples/perps/stocks.ini`: NVDA and TSLA, 15 Jan to 2 Dec 2026.

| | Return | Largest fall | Trades | First half | Second half |
|---|---|---|---|---|---|
| hold long | -20.29% | -42.42% | 2 | -7.47% | -11.38% |
| trend long/short | -23.97% | -41.81% | 88 | +6.08% | -29.81% |
| drift long/short | +11.38% | -11.98% | 195 | -2.90% | +14.63% |
| drift long only | +16.31% | -6.94% | 102 | +6.07% | +9.74% |
| strong/weak pair | +4.40% | -18.56% | 55 | -10.78% | +10.37% |

- **The trend rule lost** on these two stocks.
- **The drift rule, long side only, was ahead in both halves.** But
  three of its 51 trades made almost all of it (the largest: +24% on
  23 Nov, when NVDA jumped before the open). Without those three, the
  rest add up to about +2%. That is too few trades to call it a rule.
- **Shorting off-hours falls lost** in the first half.

Not checked: the venue's real fee (5 bps is a guess), funding hour by
hour (a flat 11% a year is used; the venue showed 0.00125% an hour on
2 Dec), and liquidations inside an hour. The stock markets are small:
about $0.2M of open interest each, $10,000 an hour traded in NVDA. The
price a trade moves is set from one look at the order book (0.03% for
$5,000 of NVDA at 04:16 New York on 2 Dec).

## Tests

`zig build test`: the unit tests, then `scripts/smoke.sh` (the command
line against candle files it makes; no network).
