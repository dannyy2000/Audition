"""Download hourly ETH prices from a public market-data API (no key, no account).

Sources, tried in order (or pick one with --source):
  binance   ETH/USDC from Binance's public data API (unreachable in some countries, e.g. Nigeria)
  coinbase  ETH/USD from Coinbase Exchange's public candles API (USDC trades in the same book on Coinbase)

Writes research/data/ethusdc_1h.csv (git-ignored) with columns: open_time (ms), open, high, low, close,
oldest first.

Usage: python3 research/fetch_prices.py [--days 120] [--source auto|binance|coinbase]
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


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=120)
    ap.add_argument("--source", choices=["auto", "binance", "coinbase"], default="auto")
    ap.add_argument("--out", default="research/data/ethusdc_1h.csv")
    args = ap.parse_args()
    want = args.days * 24

    sources = {"binance": from_binance, "coinbase": from_coinbase}
    order = ["binance", "coinbase"] if args.source == "auto" else [args.source]
    rows: list[list] = []
    for name in order:
        try:
            rows = sources[name](want)
            print(f"source: {name}")
            break
        except (urllib.error.URLError, TimeoutError, OSError) as e:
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
