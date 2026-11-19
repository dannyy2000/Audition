"""E1: can luck get a no-skill manager promoted?

Simulates no-skill contestants whose daily paired score d = ghost - incumbent is
i.i.d. N(0, 1) (zero true edge), and counts how often each promotion rule
promotes at least one of them in a season.

Rules compared:
  naive      mean(d) > 1 standard error, checked every day from day 2
  z1_min3    mean(d) > 1 standard error, checked every day from day 3
             (same test as a z = 1, minShadowEpochs = 3 graduation gate;
             drawdown filters and challenge windows are not modelled)
  audition   paired t-stat >= Student-t critical value at alpha / (S * 4),
             checked only on days 21, 28, 35, 42

Also prints the promotion-bar table from the README and, as a first look at
R2, the chance that a genuinely skilled contestant gets promoted by day 42.

Usage: python3 research/e1_luck.py [--seeds 2000]
"""

import argparse

import numpy as np
from scipy import stats

DAYS = 42
CHECKPOINTS = (21, 28, 35, 42)
ALPHA = 0.05


def bars(slots: int) -> dict[int, float]:
    """One-sided Bonferroni critical t-values for each checkpoint."""
    a = ALPHA / (slots * len(CHECKPOINTS))
    return {n: stats.t.ppf(1 - a, df=n - 1) for n in CHECKPOINTS}


def running_t(d: np.ndarray) -> np.ndarray:
    """t-stat of the running mean for every prefix length. d: (bots, days)."""
    n = np.arange(1, d.shape[1] + 1)
    mean = np.cumsum(d, axis=1) / n
    sq = np.cumsum(d**2, axis=1)
    with np.errstate(invalid="ignore", divide="ignore"):
        var = (sq - n * mean**2) / (n - 1)
        t = mean / np.sqrt(var / n)
    return t  # column k is the t-stat after k + 1 days


def promoted(d: np.ndarray, slots: int) -> dict[str, np.ndarray]:
    """Boolean per bot: was it ever promoted under each rule?"""
    t = running_t(d)
    b = bars(slots)
    audition = np.zeros(d.shape[0], dtype=bool)
    for n, crit in b.items():
        audition |= t[:, n - 1] >= crit
    return {
        "naive": (t[:, 1:] > 1.0).any(axis=1),
        "z1_min3": (t[:, 2:] > 1.0).any(axis=1),
        "audition": audition,
    }


def season_rates(rng, bots: int, slots: int, seeds: int, edge: float = 0.0) -> dict[str, tuple[float, float]]:
    """Returns rule -> (share of seasons with >= 1 promotion, mean promoted bots per season)."""
    any_hit = {k: 0 for k in ("naive", "z1_min3", "audition")}
    count = {k: 0.0 for k in any_hit}
    for _ in range(seeds):
        d = rng.standard_normal((bots, DAYS)) + edge
        for k, p in promoted(d, slots).items():
            any_hit[k] += bool(p.any())
            count[k] += p.sum()
    return {k: (any_hit[k] / seeds, count[k] / seeds) for k in any_hit}


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=2000)
    ap.add_argument("--seed", type=int, default=7)
    args = ap.parse_args()
    rng = np.random.default_rng(args.seed)

    print("Promotion bars (one-sided, overall alpha = 5%)")
    print(f"  {'S':>3} " + " ".join(f"day{n:>3}" for n in CHECKPOINTS))
    for s in (10, 16):
        print(f"  {s:>3} " + " ".join(f"{v:>6.2f}" for v in bars(s).values()))

    print(f"\nNo-skill contestants, {args.seeds} seasons each")
    print(f"  {'scenario':<34} {'rule':<9} {'P(>=1 false promo)':>19} {'false promos/season':>20}")
    for label, bots, slots in (
        ("S = 16 slots, 16 contestants", 16, 16),
        ("S = 10 slots, 10 contestants", 10, 10),
        ("100 contestants, bar set for S=16", 100, 16),
    ):
        for rule, (p_any, mean_n) in season_rates(rng, bots, slots, args.seeds).items():
            print(f"  {label:<34} {rule:<9} {p_any:>19.1%} {mean_n:>20.2f}")

    print("\nR2 preview: P(skilled contestant promoted by day 42), audition rule, S = 16")
    print(f"  {'daily IR':>8} {'P(promoted)':>12}")
    for ir in (0.1, 0.2, 0.3, 0.4, 0.6, 0.8):
        d = rng.standard_normal((args.seeds, DAYS)) + ir
        p = promoted(d, 16)["audition"].mean()
        print(f"  {ir:>8.1f} {p:>12.1%}")


if __name__ == "__main__":
    main()
