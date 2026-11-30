"""E7: is the checkpoint t-test fooled by awkward score distributions, and would a "betting" test do better?

Findings (python3 research/e7_betting.py):
  1. The current t-test is fooled by TAIL SELLERS: small gains most days, a rare large loss (what a narrow LP range
     looks like). Over 21 days many never hit the loss, their measured volatility is tiny, and t explodes.
  2. A RISK FLOOR on the volatility in the t-statistic fixes this without costing power against skilled agents.
  3. The betting test is valid under any distribution, but with an honest bound on the worst day it is far too slow
     to promote anyone within a 42-day season. Kept as measured future work, not built on-chain.
  4. Streaky (autocorrelated) scores inflate false promotions under every variant tried; Newey-West standard errors
     make small samples worse. To be measured on real prices (R2).

Each contestant starts with an imaginary bankroll E = 1 and, every day, bets a fraction of it on its daily paired
score d (ghost minus passive): E <- E x (1 + lam x d / B). B is a bound on the worst day (d >= -B); a day worse than
that disqualifies the contestant (E = 0). lam is chosen from past days only (a predictable "GRAPA"-style plug-in,
Waudby-Smith & Ramdas 2023), clipped to [0, 1/2]. A contestant is promoted the first day E >= S / alpha.

Why it is valid: if a contestant has no edge (E[d | past] <= 0) and d >= -B always, E is a nonnegative
supermartingale, so by Ville's inequality P(E ever reaches S / alpha) <= alpha / S, whatever the score
distribution and however often it is checked. A union over S slots gives <= alpha overall.

Compared with the current rule (paired t-stat >= Bonferroni Student-t bar on days 21, 28, 35, 42), on:
  no-skill score distributions: normal; fat-tailed (Student t, 3 df); "tail seller" (small gain most days,
  rare large loss, mean 0); streaky (AR(1), rho = 0.3)
  skilled contestants: normal scores with daily information ratio 0.2 ... 0.8

Scores are in units of the daily standard deviation, as in E1. Usage: python3 research/e7_betting.py [--seeds 2000]
"""

import argparse

import numpy as np
from scipy import stats

DAYS = 42
CHECKPOINTS = (21, 28, 35, 42)
ALPHA = 0.05
SLOTS = 16
LAM_MAX = 0.5


# ---------------------------------------------------------------------------
# Score generators: (n, DAYS) arrays of daily paired scores, sd ~ 1
# ---------------------------------------------------------------------------


def normal(rng, n, edge=0.0):
    return rng.standard_normal((n, DAYS)) + edge


def fat_tailed(rng, n, edge=0.0):
    df = 3
    return rng.standard_t(df, (n, DAYS)) / np.sqrt(df / (df - 2)) + edge


def tail_seller(rng, n, q=1 / 30):
    """Gains a small amount most days, loses L with probability q; mean 0, sd 1."""
    loss = np.sqrt((1 - q) / q)  # with gain = q L / (1 - q), the variance is q L^2 / (1 - q) = 1
    gain = q * loss / (1 - q)
    return np.where(rng.random((n, DAYS)) < q, -loss, gain)


def tail_seller_noisy(rng, n, q=1 / 30, noise=0.5):
    """Daily noise plus a rare crash; mean 0, sd 1. A more realistic narrow-range profile."""
    loss = np.sqrt((1 - noise**2) * (1 - q) / q)
    gain = q * loss / (1 - q)
    return np.where(rng.random((n, DAYS)) < q, -loss, gain) + noise * rng.standard_normal((n, DAYS))


def streaky(rng, n, rho=0.3):
    e = rng.standard_normal((n, DAYS)) * np.sqrt(1 - rho**2)
    d = np.empty_like(e)
    d[:, 0] = rng.standard_normal(n)
    for t in range(1, DAYS):
        d[:, t] = rho * d[:, t - 1] + e[:, t]
    return d


# ---------------------------------------------------------------------------
# Rules
# ---------------------------------------------------------------------------


def t_rule(d, floor=0.0, lags=0):
    """Checkpoint t-test. floor: minimum daily sd used in the denominator (risk floor). lags: Newey-West lags.
    Returns the promotion day (1-based) or 0 if never promoted."""
    a = ALPHA / (SLOTS * len(CHECKPOINTS))
    day = np.zeros(d.shape[0], dtype=int)
    for c in CHECKPOINTS:
        x = d[:, :c]
        m = x.mean(axis=1)
        dev = x - m[:, None]
        var = (dev**2).sum(axis=1) / (c - 1)
        for lag in range(1, lags + 1):
            var += 2 * (1 - lag / (lags + 1)) * (dev[:, lag:] * dev[:, :-lag]).sum(axis=1) / (c - 1)
        sd = np.sqrt(np.maximum(var, floor**2))
        with np.errstate(invalid="ignore", divide="ignore"):
            t = m / (sd / np.sqrt(c))
        hit = (day == 0) & (t >= stats.t.ppf(1 - a, c - 1))
        day[hit] = c
    return day


T_VARIANTS = {
    "t-test (current)": {},
    "t + Newey-West(3)": {"lags": 3},
    "t + risk floor 0.5": {"floor": 0.5},
    "t + risk floor 0.75": {"floor": 0.75},
}


def betting_rule(d, bound):
    """Betting e-process, checked every day. Returns the promotion day or 0."""
    x = d / bound
    n_agents = d.shape[0]
    e = np.ones(n_agents)
    alive = np.ones(n_agents, dtype=bool)
    s1 = np.zeros(n_agents)
    s2 = np.zeros(n_agents)
    day = np.zeros(n_agents, dtype=int)
    threshold = SLOTS / ALPHA
    for t in range(DAYS):
        # Bet size from past days only: lam = mean / (mean^2 + var), shrunk toward 0 early on, clipped to [0, 1/2].
        k = t
        m = np.where(k > 0, s1 / np.maximum(k, 1), 0.0)
        v = np.where(k > 1, (s2 - k * m**2) / np.maximum(k - 1, 1), 1.0 / bound**2)
        lam = np.clip(m / (m**2 + v + 1e-12), 0.0, LAM_MAX) * (k / (k + 3))
        xt = x[:, t]
        alive &= xt >= -1.0  # a day beyond the bound disqualifies
        e = np.where(alive, e * (1 + lam * np.maximum(xt, -1.0)), 0.0)
        s1 += xt
        s2 += xt**2
        hit = (day == 0) & (e >= threshold)
        day[hit] = t + 1
    return day


# ---------------------------------------------------------------------------


def false_promotion(rng, gen, seeds, bounds):
    """Share of seasons (16 no-skill contestants) in which anyone is promoted, per rule."""
    d = gen(rng, seeds * SLOTS).reshape(seeds, SLOTS, DAYS)
    flat = d.reshape(-1, DAYS)
    out = {k: (t_rule(flat, **kw).reshape(seeds, SLOTS) > 0).any(axis=1).mean() for k, kw in T_VARIANTS.items()}
    for b in bounds:
        out[f"betting, B = {b}"] = (betting_rule(flat, b).reshape(seeds, SLOTS) > 0).any(axis=1).mean()
    return out


def power(rng, ir, seeds, bounds):
    d = normal(rng, seeds, ir)
    res = {}
    for k, kw in T_VARIANTS.items():
        day = t_rule(d, **kw)
        res[k] = (np.mean(day > 0), np.mean(day[day > 0]) if (day > 0).any() else float("nan"))
    for b in bounds:
        day = betting_rule(d, b)
        res[f"betting, B = {b}"] = (np.mean(day > 0), np.mean(day[day > 0]) if (day > 0).any() else float("nan"))
    return res


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=2000)
    ap.add_argument("--seed", type=int, default=7)
    args = ap.parse_args()
    rng = np.random.default_rng(args.seed)
    bounds = (3, 6)

    print(f"{SLOTS} slots, {DAYS} days, alpha = {ALPHA:.0%}; betting threshold S/alpha = {SLOTS / ALPHA:.0f}")
    print("\nNo-skill contestants: share of seasons with a false promotion (target <= 5%)")
    gens = {
        "normal": lambda r, n: normal(r, n),
        "fat-tailed (t, 3 df)": lambda r, n: fat_tailed(r, n),
        "tail seller, pure": lambda r, n: tail_seller(r, n),
        "tail seller + noise 0.5": lambda r, n: tail_seller_noisy(r, n),
        "tail seller + noise 0.7": lambda r, n: tail_seller_noisy(r, n, noise=0.7),
        "tail seller, crash 1/60 days": lambda r, n: tail_seller_noisy(r, n, q=1 / 60),
        "streaky (AR1, rho 0.3)": lambda r, n: streaky(r, n),
    }
    rows = {name: false_promotion(rng, g, args.seeds, bounds) for name, g in gens.items()}
    rules = list(next(iter(rows.values())).keys())
    print(f"  {'scores':<32}" + "".join(f"{r:>21}" for r in rules))
    for name, res in rows.items():
        print(f"  {name:<32}" + "".join(f"{res[r]:>21.1%}" for r in rules))

    print("\nSkilled contestant (normal scores): P(promoted by day 42), and mean promotion day when promoted")
    print(f"  {'daily IR':<10}" + "".join(f"{r:>21}" for r in rules))
    for ir in (0.4, 0.6, 0.8, 1.0):
        res = power(rng, ir, args.seeds, bounds)
        print(f"  {ir:<10.1f}" + "".join(f"{res[r][0]:>12.1%} day {res[r][1]:>4.1f}" for r in rules))


if __name__ == "__main__":
    main()
