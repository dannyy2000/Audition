"""Download hourly ETH/USDC candles from Binance's public market-data API (no key, no account).

Writes research/data/ethusdc_1h.csv (git-ignored) with columns: open_time, open, high, low, close.

Usage: python3 research/fetch_prices.py [--days 120]
"""

import argparse
import csv
import json
import os
import time
import urllib.request

URL = "https://data-api.binance.vision/api/v3/klines?symbol=ETHUSDC&interval=1h&limit=1000&endTime={end}"


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--days", type=int, default=120)
    ap.add_argument("--out", default="research/data/ethusdc_1h.csv")
    args = ap.parse_args()

    want = args.days * 24
    rows: list[list] = []
    end = int(time.time() * 1000)
    while len(rows) < want:
        with urllib.request.urlopen(URL.format(end=end), timeout=30) as r:
            batch = json.load(r)
        if not batch:
            break
        rows = batch + rows
        end = batch[0][0] - 1
    rows = rows[-want:]

    os.makedirs(os.path.dirname(args.out), exist_ok=True)
    with open(args.out, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["open_time", "open", "high", "low", "close"])
        for k in rows:
            w.writerow([k[0], k[1], k[2], k[3], k[4]])
    print(f"wrote {len(rows)} hourly candles to {args.out}")


if __name__ == "__main__":
    main()
