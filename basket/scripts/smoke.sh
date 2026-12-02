#!/bin/sh
# basket on the command line, against candle files made here. No network.
# Usage: smoke.sh BASKET
set -u
B=$1
cd "$(dirname "$0")/.." || exit 1
T=$(mktemp -d)
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*) T=$(cd "$T" && pwd -W) ;; esac
trap 'rm -rf "$T"' EXIT
n=0
fail=0
check() {
	n=$((n + 1))
	if eval "$2"; then echo "ok $n - $1"; else
		echo "not ok $n - $1"
		fail=1
	fi
}
printf '[basket]\nstart = 1000\n[token AAA]\nweight = 0.5\n[token BBB]\nweight = 0.3\ndrift = no\n' >"$T/b.ini"
mkdir "$T/data"
for name in AAA BBB; do
	echo "ts,open,high,low,close,volume" >"$T/data/$name.csv"
	i=0
	while [ $i -lt 400 ]; do
		ts=$((1780272000 + i * 3600))
		p=$((100 + i / 10))
		echo "$ts,$p,$p,$p,$p,1" >>"$T/data/$name.csv"
		i=$((i + 1))
	done
done

check "version prints the version" '"$B" version | grep -q "^basket 0\."'
check "no arguments: the usage, exit 2" '"$B" >/dev/null 2>"$T/e"; [ $? -eq 2 ] && grep -q "^usage: basket check" "$T/e"'
check "check says what the basket holds" '"$B" check "$T/b.ini" >"$T/o" && grep -q "^AAA: 50.0% of the basket" "$T/o" && grep -q "^BBB: 30.0% of the basket.*no drift trades" "$T/o" && grep -q "^USDC: 20.0%" "$T/o"'
check "backtest compares the strategies with holding" '"$B" backtest "$T/b.ini" >"$T/o" && grep -q "^Whole history: 2026-06-01 to 2026-06-17 (400 hours)" "$T/o" && grep -q "^hold  *+" "$T/o" && grep -q "^basket + drift" "$T/o" && grep -q "^Second half" "$T/o"'
check "backtest takes --data" '"$B" backtest "$T/b.ini" --data "$T/data" | grep -q "^all "'
check "a missing candle file is named" '"$B" backtest "$T/b.ini" --data "$T/none" >/dev/null 2>"$T/e"; [ $? -eq 1 ] && grep -q "AAA.csv can.t be read" "$T/e" && grep -q "basket fetch" "$T/e"'
printf '[basket]\nband = 7\n[token AAA]\nweight = 0.5\n' >"$T/bad.ini"
check "a bad line in the basket file is named" '"$B" check "$T/bad.ini" >/dev/null 2>"$T/e"; [ $? -eq 1 ] && grep -q "line 2" "$T/e"'
check "the example basket reads" '"$B" check examples/stocks/basket.ini | grep -q "^USDC: 15.0%"'
printf '[perp]\nstart = 1000\n[trend]\ndays = 2\n[pair]\ndays = 2\n[market AAA]\nweight = 0.5\nsymbol = AAA\n[market BBB]\nweight = 0.5\nsymbol = BBB\ndrift = no\n' >"$T/p.ini"
check "check reads a perp file" '"$B" check "$T/p.ini" >"$T/o" && grep -q "^AAA: 50.0% of the account" "$T/o" && grep -q "^perp markets: fee 5.0 bps a trade, funding 11.0% a year" "$T/o"'
check "backtest of a perp file compares long and short rules" '"$B" backtest "$T/p.ini" >"$T/o" && grep -q "^hold long  *+" "$T/o" && grep -q "^trend long/short" "$T/o" && grep -q "^trend short only" "$T/o" && grep -q "^strong/weak pair" "$T/o" && grep -q "paid by longs to shorts" "$T/o"'
check "the example perp files read" '"$B" check examples/perps/crypto.ini | grep -q "every day" && "$B" check examples/perps/stocks.ini | grep -q "weekdays"'
[ $fail -eq 0 ] && echo "all ok ($n checks)"
exit $fail
