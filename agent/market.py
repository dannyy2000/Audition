"""Market data and ghost scoring for off-chain replays.

Mirrors the on-chain rules in floating point:
- a ghost gets the same capital each epoch, valued in token1 (the quote, e.g. USDC);
- its value follows the standard concentrated-liquidity formulas (GhostMath.sol);
- its fees follow the v4 fee meter: per unit of liquidity, fee/(1-fee) * |move in sqrt(price)| when the price
  rises (paid in token1) and fee/(1-fee) * |move in 1/sqrt(price)| when it falls (paid in token0), counted only
  while the price is inside the range.

Replay simplification: within an hour the price path is taken as open -> low -> high -> close (or open -> high
-> low -> close on down candles). Real paths wiggle more, so fees here are a lower bound, for every contestant
alike (the incumbent included), which keeps the paired comparison fair.
"""

from __future__ import annotations

import csv
import math
from dataclasses import dataclass

TICK_BASE = 1.0001


@dataclass(frozen=True)
class Candle:
    open: float
    high: float
    low: float
    close: float

    def path(self) -> list[float]:
        if self.close >= self.open:
            return [self.open, self.low, self.high, self.close]
        return [self.open, self.high, self.low, self.close]


def price_to_tick(price: float) -> int:
    return math.floor(math.log(price) / math.log(TICK_BASE))


def tick_to_price(tick: int) -> float:
    return TICK_BASE**tick


def load_candles(path: str) -> list[Candle]:
    """CSV with columns open, high, low, close (as written by research/fetch_prices.py)."""
    with open(path, newline="") as f:
        return [Candle(float(r["open"]), float(r["high"]), float(r["low"]), float(r["close"])) for r in csv.DictReader(f)]


def synthetic_candles(hours: int, seed: int = 7, hourly_vol: float = 0.006, start: float = 3000.0) -> list[Candle]:
    """Geometric random walk, for testing the pipeline only. Not evidence of anything."""
    import random

    rng = random.Random(seed)
    candles, price = [], start
    for _ in range(hours):
        steps = [price]
        for _ in range(12):  # 5-minute steps
            steps.append(steps[-1] * math.exp(rng.gauss(0, hourly_vol / math.sqrt(12))))
        candles.append(Candle(steps[0], max(steps), min(steps), steps[-1]))
        price = steps[-1]
    return candles


def range_candles(
    hours: int, seed: int = 11, hourly_vol: float = 0.006, reversion: float = 0.25, start: float = 3000.0
) -> list[Candle]:
    """Range-bound prices: a mean-reverting walk around `start` (log-price OU process). Used by the demo, where a
    regime in which range-picking skill genuinely pays lets the whole lifecycle play out. Not evidence of anything."""
    import random

    rng = random.Random(seed)
    candles, x = [], 0.0
    for _ in range(hours):
        steps = [x]
        for _ in range(12):
            steps.append(steps[-1] - reversion / 12 * steps[-1] + rng.gauss(0, hourly_vol / math.sqrt(12)))
        prices = [start * math.exp(v) for v in steps]
        candles.append(Candle(prices[0], max(prices), min(prices), prices[-1]))
        x = steps[-1]
    return candles


# ---------------------------------------------------------------------------
# Position maths (same formulas as src/libraries/GhostMath.sol)
# ---------------------------------------------------------------------------


def value_per_liquidity(sp: float, sa: float, sb: float) -> float:
    """Value in token1 of one unit of liquidity in [sa, sb] (sqrt prices) at sqrt price sp."""
    if sp <= sa:
        return sp * sp * (sb - sa) / (sa * sb)
    if sp >= sb:
        return sb - sa
    return 2 * sp - sa - sp * sp / sb


def fee_per_liquidity(path: list[float], sa: float, sb: float, fee: float, end_price: float) -> float:
    """Fees (valued in token1 at end_price) earned per unit of liquidity in [sa, sb] along a price path."""
    k = fee / (1 - fee)
    total = 0.0
    for p0, p1 in zip(path, path[1:]):
        s0, s1 = math.sqrt(p0), math.sqrt(p1)
        lo, hi = max(min(s0, s1), sa), min(max(s0, s1), sb)
        if hi <= lo:
            continue
        if s1 > s0:  # price up: token1 paid in
            total += k * (hi - lo)
        else:  # price down: token0 paid in, valued at the end price
            total += k * (1 / lo - 1 / hi) * end_price
    return total


FULL_RANGE = (-887_200, 887_200)


def epoch_return(
    lower: int,
    upper: int,
    start_price: float,
    end_price: float,
    path: list[float],
    fee: float,
    capital: float = 1.0,
    max_liquidity: float | None = None,
) -> float:
    """Return over one epoch of `capital` (token1) put into [lower, upper] at start_price."""
    sa, sb = math.sqrt(tick_to_price(lower)), math.sqrt(tick_to_price(upper))
    s0, s1 = math.sqrt(start_price), math.sqrt(end_price)
    liquidity = capital / value_per_liquidity(s0, sa, sb)
    if max_liquidity is not None:
        liquidity = min(liquidity, max_liquidity)
    idle = capital - liquidity * value_per_liquidity(s0, sa, sb)
    end_value = liquidity * value_per_liquidity(s1, sa, sb) + idle
    end_value += liquidity * fee_per_liquidity(path, sa, sb, fee, end_price)
    return end_value / capital - 1


def snap(tick: float, grid: int, up: bool) -> int:
    return int(math.ceil(tick / grid) * grid) if up else int(math.floor(tick / grid) * grid)


# ---------------------------------------------------------------------------
# What a contestant is allowed to see
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class MarketView:
    """Relative statistics only: no dates, no asset name, no absolute price (limits look-ahead from memory)."""

    hourly_returns_pct: list[float]  # last 24 hourly close-to-close moves, oldest first
    hourly_vol_pct: float  # realised volatility of those moves
    change_24h_pct: float
    high_24h_pct: float  # 24h high, relative to the current price
    low_24h_pct: float
    last_hour_range_pct: float


def market_view(candles: list[Candle], now: int, lookback: int = 24) -> MarketView:
    window = candles[max(0, now - lookback) : now]
    closes = [c.close for c in window]
    current = closes[-1]
    rets = [100 * (b / a - 1) for a, b in zip(closes, closes[1:])]
    mean = sum(rets) / len(rets) if rets else 0.0
    vol = math.sqrt(sum((r - mean) ** 2 for r in rets) / max(1, len(rets) - 1)) if len(rets) > 1 else 0.0
    last = window[-1]
    return MarketView(
        hourly_returns_pct=[round(r, 3) for r in rets],
        hourly_vol_pct=round(vol, 3),
        change_24h_pct=round(100 * (current / closes[0] - 1), 3),
        high_24h_pct=round(100 * (max(c.high for c in window) / current - 1), 3),
        low_24h_pct=round(100 * (min(c.low for c in window) / current - 1), 3),
        last_hour_range_pct=round(100 * (last.high / last.low - 1), 3),
    )
