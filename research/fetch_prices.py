"""Download hourly ETH prices from a public market-data API (no key, no account).

Sources, tried in order (or pick one with --source):
  binance   ETH/USDC from Binance's public data API (unreachable in some countries, e.g. Nigeria)
  coinbase  ETH/USD from Coinbase Exchange's public candles API (USDC trades in the same book on Coinbase)
  cryptocompare  ETH/USD hourly OHLC aggregated across exchanges (a data site, not an exchange). An API key is
                 optional: set CRYPTOCOMPARE_API_KEY if the free tier asks for one
  coingecko ETH/USD, one price per hour only (no intra-hour high/low) and at most 90 days. Last resort: candles
            are built from consecutive prices, so fee scoring misses moves inside each hour

Writes research/data/ethusdc_1h.csv (git-ignored) with columns: open_time (ms), open, high, low, close,
oldest first.

Usage: python3 research/fetch_prices.py [--days 120] [--source auto|binance|coinbase|cryptocompare|coingecko]
"""

import argparse
import csv
import json
import os
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

BINANCE = "https://data-api.binance.vision/api/v3/klines?symbol=ETHUSDC&interval=1h&limit=1000&endTime={end}"
COINBASE = "https://api.exchange.coinbase.com/products/ETH-USD/candles?granularity=3600&start={start}&end={end}"
CRYPTOCOMPARE = "https://min-api.cryptocompare.com/data/v2/histohour?fsym=ETH&tsym=USD&limit=2000&toTs={to}"
COINGECKO = "https://api.coingecko.com/api/v3/coins/ethereum/market_chart?vs_currency=usd&days={days}"
HEADERS = {"User-Agent": "audition-research/1.0", "Accept": "application/json"}
HOUR_MS = 3_600_000


def get(url: str):
    req = urllib.request.Request(url, headers=HEADERS)
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def from_binance(want: int) -> list[list]:
    rows: list[list] = []
    end = int(time.time() * 1000)
    while len(rows) < want:
        batch = get(BINANCE.format(end=end))  # [open_time, open, high, low, close, ...], oldest first
        if not batch:
            break
        rows = [[k[0], k[1], k[2], k[3], k[4]] for k in batch] + rows
        end = batch[0][0] - 1
    return rows[-want:]


def from_coinbase(want: int) -> list[list]:
    """Coinbase returns at most 300 candles per request, newest first: [time (s), low, high, open, close, volume]."""
    iso = lambda ms: datetime.fromtimestamp(ms / 1000, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")  # noqa: E731
    candles: dict[int, list] = {}
    end = int(time.time() * 1000) // HOUR_MS * HOUR_MS
    while len(candles) < want:
        start = end - 300 * HOUR_MS
        batch = get(COINBASE.format(start=iso(start), end=iso(end)))
        if not batch:
            break
        for t, low, high, open_, close, _vol in batch:
            candles[t * 1000] = [t * 1000, open_, high, low, close]
        end = start
        time.sleep(0.4)  # stay well under the public rate limit
    return [candles[t] for t in sorted(candles)][-want:]


def from_cryptocompare(want: int) -> list[list]:
    """Up to 2,000 hourly candles per request, oldest first: {time (s), open, high, low, close, ...}."""
    key = os.environ.get("CRYPTOCOMPARE_API_KEY")
    candles: dict[int, list] = {}
    to = int(time.time())
    while len(candles) < want:
        url = CRYPTOCOMPARE.format(to=to) + (f"&api_key={key}" if key else "")
        body = get(url)
        if body.get("Response") != "Success":
            raise OSError(f"CryptoCompare: {body.get('Message', 'error')}")
        batch = [c for c in body["Data"]["Data"] if c["close"] > 0]
        if not batch:
            break
        for c in batch:
            candles[c["time"] * 1000] = [c["time"] * 1000, c["open"], c["high"], c["low"], c["close"]]
        to = batch[0]["time"] - 3600
        time.sleep(0.4)
    return [candles[t] for t in sorted(candles)][-want:]


def from_coingecko(want: int) -> list[list]:
    """Hourly prices (2-90 days of history). Each candle spans two consecutive prices; no intra-hour range."""
    days = min(90, max(2, want // 24 + 1))
    prices = get(COINGECKO.format(days=days))["prices"]  # [[ms, price], ...], oldest first
    rows = [[t, p0, max(p0, p1), min(p0, p1), p1] for (_, p0), (t, p1) in zip(prices, prices[1:])]
    if len(rows) < want:
        print(f"warning: CoinGecko gives at most 90 days of hourly prices; got {len(rows)} hours")
    print("warning: CoinGecko has no intra-hour high/low, so ghost fees from moves inside each hour are missed")
    return rows[-want:]


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=120)
    ap.add_argument("--source", choices=["auto", "binance", "coinbase", "cryptocompare", "coingecko"], default="auto")
    ap.add_argument("--out", default="research/data/ethusdc_1h.csv")
    args = ap.parse_args()
    want = args.days * 24

    sources = {
        "binance": from_binance,
        "coinbase": from_coinbase,
        "cryptocompare": from_cryptocompare,
        "coingecko": from_coingecko,
    }
    order = list(sources) if args.source == "auto" else [args.source]
    rows: list[list] = []
    for name in order:
        try:
            rows = sources[name](want)
            print(f"source: {name}")
            break
        except (urllib.error.URLError, TimeoutError, OSError, KeyError, ValueError) as e:
            print(f"{name} unreachable ({getattr(e, 'reason', e)}); trying the next source")
    if not rows:
        raise SystemExit("no source reachable: check the internet connection")

    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    with open(args.out, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["open_time", "open", "high", "low", "close"])
        w.writerows(rows)
    first = datetime.fromtimestamp(rows[0][0] / 1000, tz=timezone.utc).date()
    last = datetime.fromtimestamp(rows[-1][0] / 1000, tz=timezone.utc).date()
    print(f"wrote {len(rows)} hourly candles ({first} to {last}) to {args.out}")


if __name__ == "__main__":
    main()
