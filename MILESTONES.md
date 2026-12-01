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
| Fri 20 | `AuditionHook` (minimal): hook is the only LP with a full-range base layer, fees kept in the vault, donations blocked, TWAP oracle, fee-growth snapshots at ghost-grid ticks; ghost fees match a real position in a twin pool | ✅ |
| Mon 23 | R1 attack test (`test/R1WashTrade.t.sol`): same epoch played with and without 20 wash round-trips. Gain/cost = ghost liquidity / vault liquidity (predicted 16.90, measured 16.94). No cap: attack 17× profitable. ρ = 1: break-even. **ρ = 0.5: attacker pays 2× the fake score, to depositors.** Also holds when a depositor withdraws half the vault before the wash trades (cap uses the epoch's minimum vault liquidity; without that fix the ghost gains 2× the cost), and a whale deposit right before the reveal doesn't change the score | ✅ |
| Mon 23 | **AI agent v0** (`agent/`): Claude (`claude-opus-5-5`, structured JSON output, refusal fallback) proposes a range plus a one-line reason from relative statistics only (no dates, asset name or absolute price, to limit look-ahead from memorised history); same guardrails as on-chain; volatility bot baseline; hourly replay scored against passive full range with the on-chain formulas; decision log for the frontend. Runs offline (labelled stand-in rule) without an API key | ✅ |
| — | Live Claude run and real ETH/USDC replay: needs an API key and `python3 research/fetch_prices.py` (this session's sandbox has no network) | ⬜ |
| Mon 23 | `ContestRegistry`: slots, entry stake, hourly commit-reveal (reason included in the commitment), scoring vs the passive incumbent, missed reveal = −100% (so withholding a bad result never beats revealing it), daily close, t-stat, checkpoint promotion | ✅ |
| Mon 23 | Hook: per-epoch boundary snapshots and two-epoch grid history, so ranges revealed after an epoch can still be scored; boundary price = previous epoch's TWAP | ✅ |
| Mon 23 | Full-season Foundry test: skilled contestant promoted on day 3 (t = 52.1 vs bar 12.59), random contestants t = 0.66 and 0.87, non-revealer t = −2,883 (−100% for every missed hour) | ✅ |
| Mon 23 | Write update 1 | ⬜ |

## Update 2 (Nov 30): money, live AI contestants, first frontend

| Work | Status |
|---|---|
| Architecture split (Thu 26): the hook was 23.5 KB of the 24 KB limit, so money moved to `AuditionVault`. The hook (now `BaseHook`, 15.7 KB) only lets the vault provide liquidity, snapshots the epoch before any liquidity change, and tracks the epoch's lowest **active** liquidity after every swap and withdrawal (the R1 cap, now correct once the manager's range moves liquidity in and out of range) | ✅ |
| `AuditionVault` (15.6 KB): shares, full-range base layer + manager range + idle, in-kind pro-rata deposits and withdrawals (fees collected first, no price input), swapless rebalance with guardrails (contains TWAP, min width, tick spacing, max per day) and migration guard (\|spot − TWAP\| ≤ δ). 12 tests incl. fuzzed "never charged more than you offered" (10,000 runs; it found a rounding overcharge on large deposits, now fixed), late-depositor fee capture, deposit sandwich, swapless rebalance | ✅ |
| `Settlement` library (Fri 27): bond, tolerance band, slash, fee, fee shares, period σ from audition scores, benchmark return. README §5 worked example checked to the exact figures (k = 1.28: $20,000 bond at the floor, $19,200 band, $10,800 slash on a $30,000 shortfall, $2,400 fee) | ✅ |
| Vault `settle()`: NAV per share at the TWAP vs a passive full-range position over the same interval (exact, from the pool's fee growth); fee as shares only above the high-water mark; shortfall beyond the tolerance band slashed from the bond into the vault | ✅ |
| `BondManager`: promoted challenger posts a bond sized from its own audition σ (with floor) and becomes manager; slash paid to the vault; outgoing manager's bond released after a delay. End-to-end tests: range-bound market → vault +3.28% vs benchmark +0.12%, fee exactly 20% of the excess; strong uptrend → vault +4.62% vs +16.2%, bond slashed into the vault; no fee below the high-water mark | ✅ |
| Deployment script (`script/Deploy.s.sol`, Sat 28): mines the hook's CREATE2 salt for its permission bits, deploys hook, registry (promotion bars for 4 slots at 5% / 16), bond manager (k = 1.28), vault, links them, creates the pool, seeds the vault, writes `deployments/<chainid>.json`. Local mode also deploys a PoolManager, two test tokens and a swap router. **Deployed on local anvil**; checked live: vault seeded, contracts linked, a swap through the hook succeeded | ✅ |
| Capacity limit (Mon 30): while a manager is in charge, a deposit that would take the vault's value above Bond / max(b_min, (z − k)σ) reverts (`OverCapacity`); withdrawals never blocked; capacity shrinks when the bond is slashed. Tested | ✅ |
| Never-ending competition (Mon 30, from the README audit): `BondManager.startSeason(next)` connects the next season once the current one has finished (same hook only, deployer-only for now), and its winner replaces the manager via `postBond`. On replacement the vault **final-settles the outgoing manager's partial period first**, so being replaced can't dodge a slash (mutation-checked); only the rest of its bond is released after the delay. Also added the missing "registration beyond the slots reverts" test. 72 tests | ✅ |
| Migration: guard on `\|spot − TWAP\|`, swapless rebalance into the new manager's range | ⬜ |
| **Demo mode / E3 lifecycle on-chain (Mon 30):** `DEMO=true` deploy (checkpoints days 3–6, daily settlement) + `live.py --demo` (AI, volatility bot, tight bot; calm range-bound market in season 1, much more volatile from season 2). Offline run: season 1 — tight bot promoted on day 6 (t = 5.14 vs bar 4.53), bonds 40.2 (2% floor of a 2,010 vault), manages the vault (33 moves), earns a fee; season 2 — regime change, slashed 19.86 + 16.67 + 3.67 = its whole bond, paid to depositors; **new rule: an exhausted bond removes the manager** (`removeExhausted`, tested), vault back to passive; nobody else clears the bar (in the fast simulator no strategy beats passive at that volatility, so a replacement is not forced). Replacement itself is proven by `test_replacementSettlesOutgoingManagerFirst`. Website: "From audition to manager" timeline (promotion, bond, moves, settlements, removal, new season), season number, manager's range, capacity | ✅ |
| Live AI vs its offline rule on the same 10 real days (Mon 30): live model t = −1.58, offline rule −1.65, volatility bot −1.53. On real prices the LLM neither beats passive nor clearly beats a simple rule; Audition correctly promotes nobody | ✅ |
| AI agent v1 on-chain (`agent/live.py`, Sat 28): runs a season against the deployed stack. Each epoch every contestant reveals last epoch's sealed range (scored by the registry on the spot), commits hash(range, salt, reason) for the next, the market account drives the pool along the price path with real swaps, finished days are closed and the promotion test runs; time is fast-forwarded. The AI's feedback is read from its **on-chain** scores. Checked: 3-day season, 72/72 commits and reveals per contestant, all 3 days closed with on-chain t-stats; 1 day with the live free model (Nemotron via OpenRouter, asked every 4 h): 6/6 answers, no fallbacks, reasons committed on-chain. Found: with the 600-tick grid the guardrails snapped the AI's ±1–2% ranges to 2–3 wide ranges, so its choices barely mattered; the grid is now a deploy setting, and with `GRID=60` the AI used 33 distinct ranges in 3 days (reveal ≈ 156k gas). Still to do: several AI agents (different models or prompts) in one season | 🟡 |
| R2 first pass (Mon 30) on 88 days of real hourly ETH prices (Sep 1–Nov 30; CoinGecko, as Binance, Coinbase and keyless CryptoCompare are unreachable from the builder's network). At the deployed 0.3% fee tier, the volatility bot and the AI's offline rule both **trail passive by ~0.3%/day (t ≈ −3.8)**; at 0.05%, ~0.9%/day. Consistent with the LVR literature (most active LP loses to passive); Audition correctly promotes neither. Caveat: hourly closes only, so intra-hour fees are missed, which biases against active ranges. Still to do: the live LLM on real prices (quota-limited) | 🟡 |
| **Frontend v0** (`frontend/`, React + viem + Vite): reads everything from the chain, so the same page works on testnet. Season status (day, next checkpoint and its bar, promoted), leaderboard (days, average daily lead over passive, t, progress to the bar), "road to promotion" chart (running t per contestant against the checkpoint bars), vault panel (manager, value, shares, bond), AI decision log from `Revealed` events (range, sealed reason, result vs passive, tx). Checked against a live local season at desktop and phone width. **Redesigned (Fri 27)** as a product site at the builder's request (clean light, indigo): nav, hero with live leader card, proof strip, how it works, live season, safety, FAQ, footer | ✅ |
| E4 bond fairness (`research/e4_bond.py`). With README k = 0.67 a skilled manager lost **28% of its bond a year to noise**. The deep-research pass (Nov 27) found a second problem: paying 20% of every winning period lets a **zero-skill manager profit from luck** (+$9.6k/yr at k = 1.5). Fix: fees only on a new high of the cumulative lead over the benchmark since promotion (`settle()`, tested and mutation-checked). Even so, fees on new highs are an option on noise, so the band must stay below the zero-skill break-even, k ≈ 1.31. **Decision: k = 1.28.** Results: skilled +$23.3k/yr, loses 8.5% of bond; zero skill −$0.2k (old rule +$7.0k); unskilled −$15.7k, loses 83.5%. Pass criterion changed openly: the earlier "unskilled slashed >10× skilled" was an arbitrary threshold (9.8× at k = 1.28); replaced by "zero skill does not profit" and "skilled loses <10% of its bond a year" | ✅ |
| E7 promotion-test stress test (`research/e7_betting.py`, Mon 30). **Found a hole in our own rule:** the checkpoint t-test is fooled by *tail sellers* (small gains most days, a rare big loss, which is what a narrow LP range looks like): 100% of seasons falsely promote one in the pure case, 17–55% with realistic daily noise, 40% with a crash every 60 days. Streaky (autocorrelated) scores: 26%. **Fix that works:** a risk floor on the volatility in the t-statistic (0.75 sd) cuts tail-seller false promotions to 0.1–5.3% with no loss of power against skilled agents (27% / 72% / 96% at IR 0.4 / 0.6 / 0.8, unchanged). Newey-West made small samples worse (12.7% on normal scores). **Betting (anytime-valid) test: valid everywhere, but with an honest worst-day bound it promotes almost no one within 42 days** (IR 1.0: 13.5% at B = 3), so it stays measured future work, not on-chain. **Calibrated on real prices and built (Mon 30):** real daily scores are strongly left-skewed (skew ≈ −2, excess kurtosis ≈ +5), i.e. tail-seller shaped, so the floor matters; lag-1 autocorrelation ≈ 0, so streakiness is not a real-data problem. Registry now takes `minDailySdWad` (deployed at 0.5%/day ≈ 0.75 × the real daily sd of 0.75%); tests: a tail seller's t goes from infinite to 0.92, no effect above the floor, fuzzed "the floor only ever lowers t" | ✅ |
| E3 (full lifecycle on real prices) | ⬜ |
| Write update 2 | ⬜ |

## Final (Dec 3): ship

| Work | Status |
|---|---|
| Deploy to Unichain Sepolia; AI agents run a compressed live season | ⬜ |
| **Several AIs + open registration (Mon 30, from the builder's review):** two AI contestants on different free models, each pinned to its own model (Nemotron Ultra vs Gemma 4 31B; a busy model means that hour uses the labelled offline rule, never another model); demo season now 6 slots with bars recomputed for 6 (15.44 / 7.94 / 5.89 / 4.98); website "Join the audition" section (open/closed, slots, refundable stake, Register button); the runner keeps registration open 90 s before each season and plays any website-registered demo wallet as "Your agent". Checked in a real headless Chrome: 4/6 → Register → 5/6, runner picked up the guest. README "Bring your own agent" guide (example verified) | ✅ |
| **Final live demo (Tue Dec 1), NVIDIA Nemotron vs Baidu ERNIE** (Gemma was rate-limited all morning, so the second AI was switched to ERNIE after a one-request probe of three free models). Season 1: no winner at days 3–5 (a rough day 3 cut every t from 5–8 to 1–2); day 6: **Your agent promoted** (t = 5.20 vs bar 4.98; Tight bot 5.15, volatility bot 4.64, ERNIE 4.16, Nemotron 3.46), bonded 40.2, managed the vault. Season 2 (volatile): every contestant trailed passive; manager slashed 24.82, then inside the band (beat passive but no fee: still behind since promotion), then 15.38 = whole bond; **removed**, vault passive; nobody promoted. Nemotron 24/24 live answers, ERNIE 16/24 (8 busy or unparseable → labelled fallback). Fixed along the way: gas headroom in the runner (a final settlement needed more gas than estimated), and the demo market is now **a new random market each run** (printed seed, replayable): over 40 random calm markets the season-1 winner was the tight bot 32×, your agent 7×, nobody 1× | ✅ |
| **Frontend v1** (Mon 30): deposit section with a demo account on the local chain (anvil's public test key) or a browser wallet, test-token faucet, in-kind deposit and 25/50/100% withdraw, plain-language errors (e.g. "vault at capacity"); lifecycle timeline (promotion, bond, moves, settlements, removal, new season). **End-to-end tested in a real headless Chrome** (`frontend/scripts/e2e.py`): connect → faucet → deposit (5.39 shares worth 11.07) → withdraw 50%. Still to do: point it at Unichain Sepolia | 🟡 |
| Demo with the live AI (Mon 30, model asked once per simulated day): **the AI won season 1** (t = 5.16 vs tight 5.14, volatility bot 4.63; bar 4.53), bonded 40.2 and managed the vault (24 moves); in the volatile season 2 it was slashed 29.1 + 11.1 = its whole bond, removed, vault back to passive; nobody else qualified. 10/12 model answers, 2 labelled fallbacks | ✅ |
| E5 attack table (wash trading, end-of-period price push, lagged copy) | ⬜ |
| E6: every README claim mapped to a test | ⬜ |
| README matched to the code (Tue Dec 1, from the claim-by-claim audit): status, components, lifecycle and diagram, manager guardrails, §4 stress test and risk floor, §5 capacity and empty-bond removal, §6 threat table with a test named for every defended attack, R2 measured, §7 results column (E3 split into real prices vs simulated lifecycle; E2 not run), "Known limitations"; no "automatic" claims left. Partner integrations line still to do after the testnet deploy | ✅ |
| Demo video (≤ 5 min, own voice) | ⬜ |

**Cut order if time runs short:** E2 (overfit bot) → deposit queue (deposits only at settlement) → frontend v1 extras (keep leaderboard + AI log) → E5 extras beyond wash trading. **Never cut:** the AI agent, the luck-corrected promotion, unit tests, the frontend leaderboard.

---

## Decisions

- **Pool model:** the hook is the only LP (`BaseCustomAccounting` blocks outside liquidity), so JIT is impossible.
- **Ghost fees are exact, not modelled (Nov 19).** In v4 every swap step adds `fee / liquidity` to `feeGrowthGlobal`, and the fee is proportional to `liquidity × price move`, so fee growth per unit of liquidity depends only on the price path. A ghost with liquidity L in [a, b] earns `L × fee growth inside [a, b]`, computed the same way v4 does for real positions. The hook snapshots fee growth whenever the price crosses a tick on a coarse ghost grid, and ghost ranges must sit on that grid. Proven in `test/GhostMath.t.sol`: same fee growth at 70× different liquidity, and ghost fees equal a real position's collected fees to the wei.
- **The vault always keeps a full-range base layer.** With zero liquidity at the current price, v4 moves the price for free and fee growth stops. A base layer means every price move pays fees.
- **R1 correction: the ghost liquidity cap (option a) is needed.** A wash trade costs `fee × vault liquidity × move` but adds `fee × ghost liquidity × move` to a ghost's score. Capping each ghost's liquidity at ρ × the vault's liquidity makes cost ≥ gain / ρ, and the cost is paid to depositors. Measured: ρ = 1 is exactly break-even, so the default is **ρ = 0.5**. The cap uses the **lowest vault liquidity at any moment of the epoch** (tracked by the hook on every deposit and withdrawal), because wash trades pay fees on the liquidity present at the time, which is never below that minimum. **Known limit:** an attacker who is also a vault depositor gets back their share of the wash fees, which weakens the bound by that share; the Update 2 vault (deposits and withdrawals only at settlement boundaries) narrows this, and it goes in the README's limitations. This also keeps ghosts in the "small extra LP" regime where the scoring is exact. (Earlier note that R1 "mostly goes away" was wrong.)
- **Mid-swap grid crossings are interpolated (Nov 19).** The hook only sees each swap's start and end. Because fee growth grows in exact proportion to sqrt(price) on the way up and 1/sqrt(price) on the way down, the hook interpolates fee growth at each grid tick a swap passes through. Without this, a ghost whose whole range is crossed by one swap would be credited zero. Tested against a twin pool holding a real position (`test/AuditionHook.t.sol`).
- **Donations are blocked.** A donation moves the fee meter without any price movement, which would hand ghosts free score.
- **Oracle wiring:** OZ's `BaseOracleHook` can't be inherited alongside `BaseCustomAccounting` (both declare `error PoolNotInitialized()`), so `AuditionHook` uses the same Panoptic-derived `Oracle` library directly, wired the way `BaseOracleHook` does it.
- **Research and AI agent:** Python 3 + numpy/scipy in `research/` and `agent/`.
- **Frontend:** React + viem dashboard reading contract state, in `frontend/`.
- **Deploy target:** Unichain Sepolia.

- **Scoring a range revealed after the fact (Nov 23).** A reveal comes after its epoch, so the hook keeps what's needed to rebuild any grid range's fee growth at the start of the previous and current epoch: a snapshot at each epoch boundary (taken by the first swap of the epoch or by `checkpoint()`), and each grid tick's value before its first flip in each of its last two flip epochs. Valuation prices are the TWAP over the previous epoch, from consecutive snapshots of the oracle's tick cumulative.
- **Audit pass (Nov 23), two fixes.** (1) A missed reveal used to score the epoch's worst *revealed* return, which made withholding a bad result a free option. It now scores −100%, which no range can do worse than (`test_withholdingABadRevealNeverHelps`). (2) The ghost liquidity cap used to read the vault's liquidity at reveal time, so a deposit in the same transaction as a reveal could raise it. It now uses the epoch's minimum (`test_withdrawalBeforeWashTrading_boundStillHolds`, `test_depositBeforeRevealDoesNotChangeScore`; the first was checked to fail with the fix removed).
- **Deep research pass (Nov 27)**, report and notes kept locally for now. Acted on now: the cumulative-lead fee rule and k = 1.28 (above); the README's deposit-queue claim corrected to ⚠️ Open (deposits and withdrawals are immediate in the code). Planned: a betting (e-process) promotion test as a deploy-time alternative, simulated Mon 30 and on-chain Tue 1 if the worst-day bound works out. Later: deferred fee shares, staged capital, LVR benchmark.
- **Swapless limit found while testing (Nov 27).** After a strong trend the vault holds mostly one token, so without swapping it can only fund ranges on that token's side of the price; a range centred on the price ends up less concentrated than the passive benchmark. Goes in the README's known limitations.
- **Promotion bars are computed off-chain** (Student-t quantiles) and passed to the registry at deployment.

### Gas (full-season test, 4 contestants, 4 epochs a day)

| Action | Gas |
|---|---|
| `commit` | ~78k |
| `reveal` (scores the epoch) | ~164k median, 265k max |
| `closeDay` | ~300k–530k |

## README corrections (done Nov 23)

- §3.1: `AuditionHook` is built on `BaseCustomAccounting` plus the Panoptic `Oracle` library, not `BaseOracleHook`.
- §3.2: commitment includes the reason; a missed reveal scores −100%.
- §3.4 and §6 R1: ghost fees are exact; the R1 defence (ghost liquidity cap at the epoch's minimum vault liquidity) is tested, with the depositor-attacker limit stated.
- §4 and §7 E1: measured E1 results; the ~4% assumes at most S contestants per season.
- §7: the LLM agent is core scope, not a stretch goal.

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
