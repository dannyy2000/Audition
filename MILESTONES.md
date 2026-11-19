# Milestones

What is actually built and tested. The [README](./README.md) describes the full design; this file tracks reality.

| Deadline | Date |
|---|---|
| Progress update 1 | Mon Nov 23 |
| Progress update 2 | Mon Nov 30 |
| Final submission | Thu Dec 3 |

The pitch is **AI-first**: AI agents earn the right to manage LP money by auditioning with zero capital and beating a passive position by more than luck. The AI contestant and the frontend are core scope, not stretch goals.

---

## Update 1 (Nov 23): the audition engine works

The part no other UHI11 entry has: zero-capital ghost auditions with a luck-corrected promotion bar.

| Day | Work | Status |
|---|---|---|
| Thu 19 | Toolchain: v4-core, OZ uniswap-hooks v1.2.1, smoke test, CI | ✅ |
| Thu 19 | E1 luck simulation (`research/e1_luck.py`), bars reproduced | ✅ |
| Thu 19 | `GhostMath`: ghost value at a price, sizing from capital, exact fees from fee growth inside the range; checked against real v4 positions | ✅ |
| Fri 20 | `AuditionHook` (minimal): hook is the only LP with a full-range base layer, TWAP oracle, fee-growth snapshots at ghost-grid ticks | ⬜ |
| Sat 21 | R1 attack test: with the ghost liquidity cap, wash trading to inflate a ghost costs at least what it gains (fees go to depositors) | ⬜ |
| Sat 21 | **AI agent v0** (off-chain, Python): reads pool stats, proposes a range plus a one-line reason; runs on replayed ETH/USDC prices | ⬜ |
| Sun 22 | `ContestRegistry`: slots, entry stake, hourly commit-reveal, daily close, t-stat, checkpoint promotion | ⬜ |
| Mon 23 | Full-season Foundry test: no-skill bots stay unpromoted, a skilled bot gets promoted | ⬜ |
| Mon 23 | Write update 1 | ⬜ |

## Update 2 (Nov 30): money, live AI contestants, first frontend

| Work | Status |
|---|---|
| `AuditionVault`: depositor shares, deposits/withdrawals at settlement boundaries, high-water mark | ⬜ |
| `Settlement`: live vault vs passive full-range benchmark at TWAP | ⬜ |
| `BondManager`: bond sized from audition σ, floor, tolerance band, slash to depositors, release delay | ⬜ |
| Migration: guard on `\|spot − TWAP\|`, swapless rebalance into the new manager's range | ⬜ |
| AI agent v1: commits and reveals on-chain (local anvil); several agents (different models or prompts) plus the volatility bot in one season | ⬜ |
| R2: real daily information ratio of the volatility bot **and the AI agent** vs passive on ETH/USDC replay; fix season length and α | ⬜ |
| **Frontend v0**: season leaderboard (each contestant's t-stat vs the bar), AI decision log with reasons | ⬜ |
| E3 (full lifecycle on real prices) and E4 (bond fairness) | ⬜ |
| Write update 2 | ⬜ |

## Final (Dec 3): ship

| Work | Status |
|---|---|
| Deploy to Unichain Sepolia; AI agents run a compressed live season | ⬜ |
| **Frontend v1**: vault page (deposit/withdraw, current manager, bond, fee and slash history), contestant pages, connects to Unichain Sepolia | ⬜ |
| E5 attack table (wash trading, end-of-period price push, lagged copy) | ⬜ |
| E6: every README claim mapped to a test | ⬜ |
| README trimmed to what is built; "Known limitations" section; partner integrations line | ⬜ |
| Demo video (≤ 5 min, own voice) | ⬜ |

**Cut order if time runs short:** E2 (overfit bot) → deposit queue (deposits only at settlement) → frontend v1 extras (keep leaderboard + AI log) → E5 extras beyond wash trading. **Never cut:** the AI agent, the luck-corrected promotion, unit tests, the frontend leaderboard.

---

## Decisions

- **Pool model:** the hook is the only LP (`BaseCustomAccounting` blocks outside liquidity), so JIT is impossible.
- **Ghost fees are exact, not modelled (Nov 19).** In v4 every swap step adds `fee / liquidity` to `feeGrowthGlobal`, and the fee is proportional to `liquidity × price move`, so fee growth per unit of liquidity depends only on the price path. A ghost with liquidity L in [a, b] earns `L × fee growth inside [a, b]`, computed the same way v4 does for real positions. The hook snapshots fee growth whenever the price crosses a tick on a coarse ghost grid, and ghost ranges must sit on that grid. Proven in `test/GhostMath.t.sol`: same fee growth at 70× different liquidity, and ghost fees equal a real position's collected fees to the wei.
- **The vault always keeps a full-range base layer.** With zero liquidity at the current price, v4 moves the price for free and fee growth stops. A base layer means every price move pays fees.
- **R1 correction: the ghost liquidity cap (option a) is needed.** A wash trade costs `fee × vault liquidity × move` but adds `fee × ghost liquidity × move` to a ghost's score. Capping each ghost's liquidity at ρ × the vault's time-weighted liquidity in its range makes cost ≥ gain / ρ, and the cost is paid to depositors. This also keeps ghosts in the "small extra LP" regime where the scoring is exact. (Earlier note that R1 "mostly goes away" was wrong.)
- **Research and AI agent:** Python 3 + numpy/scipy in `research/` and `agent/`.
- **Frontend:** React + viem dashboard reading contract state, in `frontend/`.
- **Deploy target:** Unichain Sepolia.

## Results so far

### E1: luck (synthetic, `python3 research/e1_luck.py`)

No-skill contestants, daily paired score i.i.d. N(0, 1), 42 days, 2,000 seasons.

| Scenario | Rule | P(≥ 1 false promotion) | False promotions / season |
|---|---|---|---|
| 16 contestants, S = 16 | mean > 1 s.e., checked daily | 100% | 9.3 |
| 16 contestants, S = 16 | Audition | **3.8%** | 0.04 |
| 100 contestants, bar set for S = 16 | mean > 1 s.e., checked daily | 100% | 58.1 |
| 100 contestants, bar set for S = 16 | Audition | 19.1% | 0.21 |

Promotion bars match the README table exactly.

**Correction needed in README §4 and E1:** the ~4% figure holds when a season has at most S contestants. With 100 contestants against a bar set for S = 16 it is 19%. Either cap contestants per season at S (the design already says "S slots"), or describe E1 as 100 bots spread across seasons of S.

### R2 preview (synthetic)

P(a contestant with true daily information ratio IR is promoted by day 42), S = 16: IR 0.3 → 13%, 0.4 → 27%, 0.6 → 72%, 0.8 → 96%. Real strategy IRs from ETH/USDC replay are still to be measured.
