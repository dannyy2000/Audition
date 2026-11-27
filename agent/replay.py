"""Replay an audition on historical (or synthetic) hourly prices.

Each hour, every contestant proposes a range for the next hour from relative statistics only. Each range is
scored against the passive full-range incumbent on the same price path; daily paired scores feed the same
t-statistic the on-chain registry uses. Every decision, with its reason, is written to a JSON-lines log
(the frontend's AI decision feed will read the same shape).

Usage:
  python3 agent/replay.py --synthetic --days 7                       # pipeline check, no data or API key
  python3 agent/replay.py --data research/data/ethusdc_1h.csv --days 14
  ANTHROPIC_API_KEY=... python3 agent/replay.py --data ... --days 3  # live Claude calls (24 per day, billed)
  python3 agent/replay.py --synthetic --days 1                       # OPENROUTER_API_KEY in .env: free model
                                                                     # (free tier: 50 requests/day = ~2 days)
"""

from __future__ import annotations

import argparse
import json
import math
import os
import sys

sys.path.insert(0, os.path.dirname(__file__))

from contestants import AIRanger, Guardrails, VolatilityBot, load_dotenv, to_ticks  # noqa: E402
from market import FULL_RANGE, epoch_return, load_candles, market_view, synthetic_candles, tick_to_price  # noqa: E402

LOOKBACK = 24


def t_stat(daily: list[float]) -> float:
    n = len(daily)
    if n < 2:
        return 0.0
    mean = sum(daily) / n
    sd = math.sqrt(sum((d - mean) ** 2 for d in daily) / (n - 1))
    return mean / (sd / math.sqrt(n)) if sd > 0 else math.copysign(math.inf, mean) if mean else 0.0


def main() -> None:
    ap = argparse.ArgumentParser()
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--data", help="CSV of hourly candles (open, high, low, close)")
    src.add_argument("--synthetic", action="store_true", help="random-walk prices: pipeline check only")
    ap.add_argument("--days", type=int, default=7)
    ap.add_argument("--fee", type=float, default=0.0005, help="pool fee (0.0005 = 5 bps, typical ETH/USDC)")
    ap.add_argument("--offline", action="store_true", help="never call the API, even if a key is set")
    ap.add_argument("--log", default="agent/logs/decisions.jsonl")
    args = ap.parse_args()
    load_dotenv()

    hours = LOOKBACK + args.days * 24
    candles = synthetic_candles(hours + 1) if args.synthetic else load_candles(args.data)[-(hours + 1) :]
    if len(candles) < hours + 1:
        sys.exit(f"need {hours + 1} candles, have {len(candles)}")

    rails = Guardrails()
    contestants = [VolatilityBot(), AIRanger(offline=True if args.offline else None)]
    history: dict[str, list[dict]] = {c.name: [] for c in contestants}
    daily: dict[str, list[float]] = {c.name: [] for c in contestants}
    os.makedirs(os.path.dirname(args.log), exist_ok=True)

    print(f"source: {'SYNTHETIC random walk (pipeline check only)' if args.synthetic else args.data}")
    for c in contestants:
        if isinstance(c, AIRanger):
            print(f"contestant {c.name}: {c.provider}" + (f" ({c.model})" if c.model else " stand-in (no API key)"))
        else:
            print(f"contestant {c.name}: rule")

    with open(args.log, "w") as log:
        for day in range(args.days):
            day_excess = {c.name: 0.0 for c in contestants}
            for hour in range(24):
                now = LOOKBACK + day * 24 + hour  # decide at the close of candle now-1, for candle now
                view = market_view(candles, now)
                start_price = candles[now - 1].close
                candle = candles[now]
                incumbent = epoch_return(*FULL_RANGE, start_price, candle.close, candle.path(), args.fee)
                for c in contestants:
                    p = c.propose(view, history[c.name])
                    lower, upper = to_ticks(p, start_price, rails)
                    r = epoch_return(lower, upper, start_price, candle.close, candle.path(), args.fee)
                    excess = r - incumbent
                    day_excess[c.name] += excess
                    record = {
                        "contestant": c.name,
                        "epoch": day * 24 + hour,
                        "lower_tick": lower,
                        "upper_tick": upper,
                        "lower_pct": round(100 * (tick_to_price(lower) / start_price - 1), 3),
                        "upper_pct": round(100 * (tick_to_price(upper) / start_price - 1), 3),
                        "reason": p.reason,
                        "source": p.source,
                        "return_pct": round(100 * r, 4),
                        "incumbent_pct": round(100 * incumbent, 4),
                        "excess_pct": round(100 * excess, 4),
                    }
                    history[c.name].append(record)
                    log.write(json.dumps(record) + "\n")
            for name, d in day_excess.items():
                daily[name].append(d)
            line = "  ".join(f"{n}: d={100 * d:+.3f}%" for n, d in day_excess.items())
            print(f"day {day + 1:>2}  {line}")

    print("\nafter", args.days, "days (paired t-stat vs passive full range):")
    for name, ds in daily.items():
        mean = 100 * sum(ds) / len(ds)
        print(f"  {name:<8} mean daily excess {mean:+.3f}%   t = {t_stat(ds):+.2f}")
    print(f"\ndecision log: {args.log}")


if __name__ == "__main__":
    main()
