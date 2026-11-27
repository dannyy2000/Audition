"""E4: bond fairness. Is a skilled-but-noisy manager left alone, and an unskilled one made to pay?

Each settlement period a manager's excess return over the benchmark is drawn as N(mu, sigma). The bond, the
tolerance band, the slash and the fee use exactly the formulas in src/libraries/Settlement.sol (README §5):

  Bond  = AUM x max(b_min, (z - k) x sigma)
  Slash = min(Bond, max(0, -excess - k x sigma x AUM))
  Fee   = phi x positive excess, only on a new high of the cumulative lead over the benchmark since
          appointment (slashes credited back), as AuditionVault.settle() does. The old rule (fee on every
          winning period) is kept for comparison: it pays a zero-skill manager for luck.
  (The share-price high-water mark is ignored here: it only lowers fees further.)

The bond is sized once from the audition's sigma and is not topped up, as in the contracts.

Pass criterion (README §7, E4): the skilled manager is not wrongly slashed on average; the unskilled one is.

Usage: python3 research/e4_bond.py [--seeds 20000]
"""

import argparse

import numpy as np

Z, K, B_MIN, PHI = 2.33, 1.28, 0.02, 0.20
AUM = 1_000_000.0
SIGMA = 0.015  # per period (monthly), as in the README example
PERIODS = 12


def run(mu: float, rng: np.random.Generator, seeds: int, k: float = K, lead_mark: bool = True) -> dict[str, float]:
    bond0 = AUM * max(B_MIN, (Z - k) * SIGMA)
    tolerance = k * SIGMA * AUM
    excess = rng.normal(mu * AUM, SIGMA * AUM, size=(seeds, PERIODS))
    bond = np.full(seeds, bond0)
    slashed = np.zeros(seeds)
    fees = np.zeros(seeds)
    slashed_periods = np.zeros(seeds)
    lead = np.zeros(seeds)  # cumulative excess since appointment, slashes credited back
    mark = np.zeros(seeds)  # best lead so far
    for t in range(PERIODS):
        x = excess[:, t]
        slash = np.minimum(bond, np.maximum(0.0, -x - tolerance))
        bond -= slash
        slashed += slash
        slashed_periods += slash > 0
        lead += x + slash
        if lead_mark:
            fees += PHI * np.minimum(np.maximum(0.0, x), np.maximum(0.0, lead - mark))
        else:
            fees += PHI * np.maximum(0.0, x)
        mark = np.maximum(mark, lead)
    return {
        "bond": bond0,
        "slashed_per_year": slashed.mean(),
        "share_of_bond_lost": slashed.mean() / bond0,
        "periods_slashed": slashed_periods.mean(),
        "fees_per_year": fees.mean(),
        "net_to_manager": fees.mean() - slashed.mean(),
        "depositor_loss_covered": slashed.mean() / max(1e-9, np.maximum(0, -excess).sum(axis=1).mean()),
    }


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=20_000)
    ap.add_argument("--seed", type=int, default=11)
    args = ap.parse_args()
    rng = np.random.default_rng(args.seed)

    managers = {
        "skilled, noisy (+1.0%/month)": 0.010,
        "zero skill (0%/month)": 0.0,
        "unskilled (-1.0%/month)": -0.010,
    }
    print(f"AUM ${AUM:,.0f}, sigma {SIGMA:.1%}/month, z={Z}, k={K}, b_min={B_MIN:.0%}, phi={PHI:.0%}, 12 months")
    print(f"{'manager':<30} {'bond':>9} {'slashed/yr':>11} {'bond lost':>10} {'months hit':>11} {'fees/yr':>9} {'net':>10}")
    results = {}
    for label, mu in managers.items():
        r = run(mu, rng, args.seeds)
        results[label] = r
        print(
            f"{label:<30} {r['bond']:>9,.0f} {r['slashed_per_year']:>11,.0f} {r['share_of_bond_lost']:>10.1%}"
            f" {r['periods_slashed']:>11.2f} {r['fees_per_year']:>9,.0f} {r['net_to_manager']:>+10,.0f}"
        )

    zero_old = run(0.0, rng, args.seeds, lead_mark=False)
    print(f"{'zero skill, OLD fee rule':<30} {zero_old['bond']:>9,.0f} {zero_old['slashed_per_year']:>11,.0f}"
          f" {zero_old['share_of_bond_lost']:>10.1%} {zero_old['periods_slashed']:>11.2f}"
          f" {zero_old['fees_per_year']:>9,.0f} {zero_old['net_to_manager']:>+10,.0f}")

    skilled, unskilled = results["skilled, noisy (+1.0%/month)"], results["unskilled (-1.0%/month)"]
    zero = results["zero skill (0%/month)"]
    print()
    print(f"skilled manager loses {skilled['share_of_bond_lost']:.1%} of its bond a year on average")
    print(f"unskilled manager loses {unskilled['share_of_bond_lost']:.1%} of its bond a year on average")
    print(f"zero-skill manager nets {zero['net_to_manager']:+,.0f}/yr (old fee rule: {zero_old['net_to_manager']:+,.0f})")
    ok = skilled["net_to_manager"] > 0 and unskilled["net_to_manager"] < 0 and zero["net_to_manager"] <= 0
    ok = ok and skilled["share_of_bond_lost"] < 0.10
    print("E4", "PASS" if ok else "FAIL",
          "(skilled nets positive and loses <10% of its bond a year to noise; zero skill does not profit; unskilled nets negative)")

    # The tolerance band k trades protection for skilled managers against bond size (Bond = (z - k) x sigma).
    print("\nTolerance band sweep (z fixed at 2.33):")
    print(f"{'k':>5} {'bond':>8} {'skilled: bond lost/yr':>22} {'unskilled: bond lost/yr':>24} {'ratio':>6}"
          f" {'skilled net':>12} {'zero-skill net':>15} {'(old rule)':>11}")
    for k in (0.67, 1.0, 1.2, 1.28, 1.35, 1.5):
        s_ = run(0.010, rng, args.seeds, k)
        u_ = run(-0.010, rng, args.seeds, k)
        z_ = run(0.0, rng, args.seeds, k)
        zo = run(0.0, rng, args.seeds, k, lead_mark=False)
        ratio = u_["slashed_per_year"] / max(1e-9, s_["slashed_per_year"])
        print(
            f"{k:>5.2f} {s_['bond']:>8,.0f} {s_['share_of_bond_lost']:>22.1%} {u_['share_of_bond_lost']:>24.1%}"
            f" {ratio:>6.1f} {s_['net_to_manager']:>+12,.0f} {z_['net_to_manager']:>+15,.0f} {zo['net_to_manager']:>+11,.0f}"
        )


if __name__ == "__main__":
    main()
