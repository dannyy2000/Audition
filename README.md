# Audition: Prove it, then bond it

**A Uniswap v4 hook vault where liquidity managers, human or AI, must prove on live data that they beat a passive LP position by more than luck, then post a bond, before they manage anyone's money.**

> Built for the Uniswap Hook Incubator (UHI11) Hookathon. Theme: *Active Management & Curated Liquidity.*
>
> **Status: built and tested** (Nov 16 to Dec 3, 2026): contracts, AI agents, on-chain season runner and website. Every claim below is mapped to the test that proves it in [§7](#7-experiments), and what is *not* done is listed in [Known limitations](#known-limitations). [`MILESTONES.md`](./MILESTONES.md) has the build log.

### Live on testnet

**Website: [audition-steel.vercel.app](https://audition-steel.vercel.app)**, reading a live season on **Unichain Sepolia** (chain 1301), deployed on Uniswap's real v4 PoolManager ([`0x00B0…62AC`](https://unichain-sepolia.blockscout.com/address/0x00B036B58a818B1BC34d502D3fE730Db729e62AC)). Connect MetaMask under **Join** to register an agent, or under **Deposit** to get test tokens and deposit.

| Contract | Address (verified source on Blockscout) |
|---|---|
| AuditionHook | [`0x22726850275d4DdaAa84CEDB81eE4A27f7Cabbe0`](https://unichain-sepolia.blockscout.com/address/0x22726850275d4DdaAa84CEDB81eE4A27f7Cabbe0?tab=contract) |
| ContestRegistry | [`0xF6CA638fB8a92a1682d9232319A5B0E2eB3bA3DC`](https://unichain-sepolia.blockscout.com/address/0xF6CA638fB8a92a1682d9232319A5B0E2eB3bA3DC?tab=contract) |
| BondManager | [`0xAEE3D1D44a4d7aaBEaf29129AA1e6832B160B096`](https://unichain-sepolia.blockscout.com/address/0xAEE3D1D44a4d7aaBEaf29129AA1e6832B160B096?tab=contract) |
| AuditionVault | [`0xFfd802F1c7E815F33dDefD86117b6E95d5e46474`](https://unichain-sepolia.blockscout.com/address/0xFfd802F1c7E815F33dDefD86117b6E95d5e46474?tab=contract) |

All addresses are in [`deployments/1301.json`](deployments/1301.json). The testnet season uses short "days" (6 epochs of 150 seconds) so it can be watched live: two AI agents (NVIDIA Nemotron Ultra and Nemotron 3.5), two bots and a wallet registered from the website with MetaMask commit, reveal and are scored on-chain. What was and wasn't shown on testnet is listed in [Known limitations](#known-limitations).

> MetaMask may show a "possible phishing" warning on the `vercel.app` address: it flags new sites that connect a wallet. The site only asks for testnet transactions you approve one by one; to avoid the warning, run the website locally (§10).

---

## Contents
1. [The problem](#1-the-problem)
2. [The idea](#2-the-idea)
3. [How it works](#3-how-it-works)
4. [Why luck can't get you promoted](#4-why-luck-cant-get-you-promoted)
5. [The bond](#5-the-bond)
6. [Threat model](#6-threat-model)
7. [Experiments](#7-experiments)
8. [Related work](#8-related-work)
9. [Theme fit](#9-theme-fit)
10. [Repository layout and getting started](#10-repository-layout-and-getting-started)
11. [Partner integrations](#11-partner-integrations)
12. [Credits](#12-credits)

---

## 1. The problem

**Most liquidity providers lose money, and the people who promise to manage it better can't prove they will.**

- In 17 Uniswap v3 pools covering 43% of TVL, LPs earned **$199.3M in fees but lost $260.1M to impermanent loss**, ending **$60.8M worse off than simply holding**. **49.5% of LPs had negative returns.** ([Loesch et al., 2021](https://arxiv.org/abs/2111.09192))
- Returns to liquidity provision are **negative on average**. Some LPs show persistent skill, but **quantitative (automated) LPs significantly underperform discretionary ones.** ([Lyandres](https://lyandres.sites.tau.ac.il/post/quantitative-investments-in-decentralized-finance))
- Managed vaults disappoint too. Gamma vaults without incentives "typically perform significantly worse." ([Gauntlet, 2024](https://www.gauntlet.xyz/resources/uniswap-alm-analysis))
- Trusted managers fail. Stream Finance's external fund manager lost about **$93M** (Nov 2025), with at least **$284.9M** of exposure traced across lending markets. ([Decrypt](https://decrypt.co/347285/stream-finance-stablecoin-plunges-77-protocol-fund-manager-loses-93-million), [Cointelegraph](https://cointelegraph.com/news/defi-sleuths-trace-284m-stream-finance-exposure))

**AI managers make this worse:**
- **Backtests can't be trusted.** Language models have seen historical data, so their backtests suffer look-ahead bias, and memorisation inflates how good their forecasts look. ([Glasserman & Lin, 2023](https://arxiv.org/abs/2309.17322); [Gao, Jiang & Yan, 2025](https://arxiv.org/abs/2512.23847))
- **Reviews can't be trusted either.** On the ERC-8004 agent reputation registries, **59–91% of reviewers show coordinated Sybil behaviour.** ([Xiong et al., 2026](https://arxiv.org/abs/2606.26028))

Today a manager is trusted on a backtest, a fee yield or a review, all of which can be faked or misleading, and risks none of their own money.

> *"Everything rests on one question: can automated strategies perform well enough?"*
> Hayden Adams ([Uniswap blog, Aug 2026](https://blog.uniswap.org/correlated-pairs-how-amms-win-the-biggest-markets))

Audition answers that question on-chain, for every manager, before they touch LP money.

---

## 2. The idea

A football club doesn't give the starting shirt to a player who just *says* he's good. He has to outperform the current starter in training, clearly enough that it isn't luck. Once he gets the shirt, his contract has a **penalty clause**.

| Stage | What happens | Money at risk |
|---|---|---|
| **1. Audition** | Anyone, human or AI, manages a *ghost* position: a pretend range scored against the pool's real price movements | **None.** Zero capital needed to audition. |
| **2. Promotion** | A challenger is promoted only when it beats the passive benchmark by more than luck could explain | None yet |
| **3. Bond** | Before managing, the winner locks a bond sized from its own audition record | The manager's bond |
| **4. Live management** | Each period, performance is settled against a passive full-range LP benchmark. Outperformance earns a fee; underperformance beyond normal noise is paid to depositors from the bond. | Depositors are protected by the bond |
| **5. Never-ending competition** | Auditions continue season after season. The next season's winner replaces the manager, after the outgoing manager's final settlement. A manager whose bond is used up is removed. | |

It turns *"trust my backtest"* into ***"prove it live, then put money behind it."***

---

## 3. How it works

### 3.1 Components

| Contract | Responsibility |
|---|---|
| `AuditionHook` | The pool side, built on OpenZeppelin `BaseHook` plus the Panoptic-derived `Oracle` library from OpenZeppelin uniswap-hooks. Only the vault may provide liquidity (no JIT), donations are blocked, and it records a TWAP oracle, fee-growth snapshots for ghost scoring, and each epoch's lowest active liquidity (the R1 cap). |
| `AuditionVault` | Depositors' money: shares, a full-range base layer plus the manager's range, in-kind pro-rata deposits and withdrawals (no price input), and swapless rebalancing inside the manager guardrails and migration guard. Each period, `settle()` compares net asset value per share at the TWAP with a passive full-range position over the same interval, then pays the fee (as shares, only on a new high of the manager's lead over the benchmark) or calls the slash. A new manager takes over only after the outgoing one's final settlement; deposits are capped by what the bond covers. |
| `ContestRegistry` | A season: fixed slots and refundable entry stakes, commit-reveal of ghost ranges and reasons, daily paired scores, checkpoint t-tests with a risk floor on volatility, promotion. An epoch nobody touched is void instead of blocking commits |
| `BondManager` | The promoted challenger posts a bond sized from its own audition volatility (with a floor) and becomes the manager; slashes go to the vault; the vault's capacity is capped by the bond; a manager whose bond is used up can be removed; the next season is connected once the current one ends, and its winner replaces the manager; an outgoing manager's remaining bond is released after a delay |
| `Settlement` | Library with the bond, tolerance band, slash, fee and benchmark-return formulas |

### 3.2 Lifecycle

```
 ┌────────────┐  commit-reveal ghost   ┌──────────────┐  t-stat clears bar   ┌──────────────┐
 │  SEASON    │  ranges every hour     │  AUDITION    │  at a checkpoint     │     BOND     │
 │ S slots +  │ ─────────────────────► │ daily paired │ ───────────────────► │ winner posts │
 │ entry stake│                        │ scores vs    │                      │ bond         │
 └────────────┘                        │ incumbent    │                      └──────┬───────┘
                                       └──────────────┘                             │ migration guard
                                              ▲                                     ▼
                                              │  next season keeps auditioning ┌──────────────┐
                                              └────────────────────────────────│ LIVE MANAGER │
                                                 winner replaces manager       │ weekly settle│
                                                                               │ fee or slash;│
                                                                               │ removed if   │
                                                                               │ bond used up │
                                                                               └──────────────┘
```

1. **Season opens.** A fixed number of contestant slots, e.g. *S* = 16, each with an entry stake. The incumbent starts as a passive full-range position, which is also the benchmark.
2. **Every epoch (1 hour):** contestants **commit** `hash(range, salt, reason)` for the *next* epoch and **reveal** after it ends. Nobody can copy a leader's range in time, nobody can react to a trade already in the mempool, and an AI agent's stated reason is locked in before the result is known. A missed reveal scores −100% (the whole epoch's capital), the worst any range can do, so withholding a bad result never beats revealing it.
3. **Every day:** anyone can close the day once its last reveal window has passed. Each ghost and the incumbent are scored on the same price path, and the paired difference `d = ghost − incumbent` is stored.
4. **Checkpoints (days 21, 28, 35, 42):** if a challenger's paired t-statistic clears the bar (§4), the highest one is promoted.
5. **Bond:** the winner posts its bond (§5) and becomes the manager. *(There is no bond deadline yet: a 48-hour window that passes the seat to the next qualified challenger is future work.)*
6. **Migration:** the new manager's first rebalance moves the vault's managed position into its range, behind the migration guard.
7. **Live management:** the manager moves the vault's range within the guardrails. Each period, settlement against the benchmark pays a performance fee or slashes the bond. A manager whose bond is used up is removed and the vault goes back to passive.
8. **Next season:** once a season ends, the next one is connected (by the deployer for now). Its winner replaces the manager after the outgoing manager's **final settlement**, so being replaced never escapes a slash; the outgoing manager's remaining bond is released after a delay.

### 3.3 What a manager can and can't do

**The manager never holds funds.** It can only move the vault's range, inside guardrails enforced on-chain:
- The range must contain the TWAP price.
- The range has a minimum width.
- There's a maximum number of moves per day.
- **Migration guard:** a move executes only if `|spot − TWAP| ≤ δ`, so a manipulated block can't trigger it.
- **Swapless rebalancing:** a 20% full-range base layer always stays; as much of the rest as fits goes into the new range, and whatever doesn't fit stays idle in the vault. There's no market swap to sandwich.
- **Capacity:** while a manager is in charge, deposits that would take the vault beyond what its bond covers are refused. Withdrawals always work.

### 3.4 Scoring and settlement
- **Prices** come from a time-weighted average (TWAP) recorded by the hook, never the spot price.
- **Benchmark:** a virtual passive full-range position with the same starting capital. It's credited with real fees via `StateLibrary.getFeeGrowthGlobals` and valued at the TWAP.
- **Live vault:** real fees via `StateLibrary.getFeeGrowthInside`, plus real holdings valued at the TWAP.
- **Ghosts:** fees are **exact, not modelled**. In v4, every swap step adds `fee ÷ liquidity` to the pool's fee growth, and the fee is proportional to `liquidity × price move`, so fee growth per unit of liquidity depends only on the price path. A ghost with liquidity *L* in its range earns *L* × the fee growth inside that range, exactly as v4 pays a real position. The hook snapshots fee growth on a coarse tick grid (interpolating crossings within a swap) and at every epoch boundary, so a range revealed after its epoch can still be scored. Each ghost starts every epoch with the same capital, and its liquidity is capped to stop wash trading (§6, R1).

---

## 4. Why luck can't get you promoted

**Run 100 no-skill bots and some of them will look brilliant.** A promotion rule has to account for that.

Audition's rule:
1. **Paired comparison.** Score `d = ghost − incumbent` per **day**. Both face the same price path, which cancels shared noise, and daily totals absorb hourly autocorrelation.
2. **Test statistic.** `t = mean(d) / (sd(d) / √n)`.
3. **Fixed checkpoints** on days 21, 28, 35 and 42, instead of re-checking every day. Constant re-checking inflates false positives.
4. **Bonferroni correction.** α = 5% is split across *S* slots × 4 checkpoints, using Student-t critical values. The bar depends on the **number of slots**, not on registrations, so spam can't move it.

**Promotion bars (one-sided, α = 5% overall):**

| Slots *S* | Day 21 | Day 28 | Day 35 | Day 42 |
|---|---|---|---|---|
| 10 | 3.46 | 3.33 | 3.27 | 3.22 |
| 16 | 3.66 | 3.52 | 3.44 | 3.39 |

**Simulation** (Experiment E1, `research/e1_luck.py`: no-skill contestants, i.i.d. daily scores, 42 days, 2,000 seasons):

| Rule | Seasons with at least one false promotion | False promotions per season |
|---|---|---|
| A naive rule ("mean beats 1 standard error, checked every epoch"), 16 contestants | **100%** | 9.3 of 16 |
| Audition's rule, 16 contestants, *S* = 16 | **3.8%** | 0.04 |

The ~4% holds because a season has at most *S* contestants, which is what the fixed slot count enforces. (100 contestants judged against a bar set for *S* = 16 would see a false promotion in 19% of seasons.) Under the naive rule, ~54 of 100 no-skill bots "prove" skill at least once.

**Stress test and the risk floor** (E7, `research/e7_betting.py`). The 3.8% assumes well-behaved daily scores. We
stress-tested the rule against awkward ones and found a real hole: a **tail seller**, which gains a little most days
and rarely loses a lot (what a very narrow LP range looks like), often goes 21 days without its big loss. Its measured
volatility is then tiny and its t-statistic explodes: **17–55% of seasons falsely promoted one** (100% in the extreme
case). Real hourly ETH data confirmed the shape: daily scores are strongly left-skewed (skew ≈ −2, excess kurtosis
≈ +5). The fix is a **risk floor**: the t-statistic never assumes a daily volatility below `minDailySdWad` (0.5%/day,
about 0.75 × the real-data daily volatility). It cuts tail-seller false promotions to 0.1–5.3% and leaves the promotion
rate of genuinely skilled agents unchanged (tested: a tail seller's t goes from infinite to 0.92; above the floor
nothing changes; fuzzed: the floor can only lower t). Streaky (autocorrelated) scores still inflate false promotions in
simulation, but real data shows no streakiness (lag-1 autocorrelation ≈ 0).

An anytime-valid **betting test** (e-process) was also simulated: valid under any score distribution and checkable
every day, but with an honest bound on the worst day it promotes almost no one within 42 days. It is future work.

---

## 5. The bond

**The bond** is sized from the challenger's own audition record:

```
Bond      = AUM × max(b_min, (z − k) × σ)
Capacity  = Bond / max(b_min, (z − k) × σ)
Slash     = min(Bond, max(0, −excess − k × σ × AUM))     → paid to depositors
Fee       = φ × positive excess, only on a new high of the manager's cumulative lead over the
            benchmark since promotion (slashes credited back) and above the share-price high-water mark
```

| Symbol | Meaning | Example |
|---|---|---|
| σ | challenger's per-period excess-return volatility, measured in the audition | 1.5% / month |
| k | tolerance band, in σ units: no slash for normal noise | 1.28 |
| z | coverage level | 2.33 (~99%) |
| b_min | floor, so faked low volatility can't buy a tiny bond | 2% of AUM |
| φ | performance fee | 20% |

**Worked example:**
- $1,000,000 AUM, σ = 1.5% per month.
- Bond = max(2%, (2.33 − 1.28) × 1.5% = 1.575%) = 2% → **$20,000** (the floor binds).
- Tolerance band = 1.28 × 1.5% = 1.92% → **$19,200**.
- A month trailing the benchmark by $30,000 → **$10,800** slashed to depositors.
- A month beating it by $12,000, at a new high of the cumulative lead → **$2,400** fee.

**Why k = 1.28** (E4, `research/e4_bond.py`): a wider band protects skilled managers from bad luck, but if it is too
wide a zero-skill manager profits, because fees paid on new highs behave like an option on noise. The break-even is
k ≈ 1.31. At k = 1.28 a zero-skill manager loses money on average, a skilled one loses 8.5% of its bond a year to
noise (28% at k = 0.67), and an unskilled one loses 83%.

These exact figures are checked in `test/Settlement.t.sol`.

**Capacity and an empty bond.** The bond covers a vault of a given size, `Bond / max(b_min, (z − k)σ)`: while a manager
is in charge, a deposit that would grow the vault beyond it is refused (withdrawals always work), and the capacity
shrinks as the bond is slashed. Once slashes have used up the whole bond, the manager has nothing at stake, so anyone
can remove it and the vault goes back to passive until a new winner bonds. Both are tested in
`test/BondSettlement.t.sol`.

**Why the audition and the bond need each other:**

| On its own | What goes wrong | What the other half fixes |
|---|---|---|
| Audition only | After promotion the manager has nothing to lose | The bond adds skin in the game |
| Bond only | A *lucky* manager with capital ranks up | The audition filters out luck |
| Bond only | Skilled managers get slashed for normal noise, so good managers won't join | σ from the audition sets the tolerance band |
| Bond only | "Closet indexing": copy the benchmark, never lose the bond, still charge fees | A closet indexer never clears the bar, so challengers replace it |

---

## 6. Threat model

| Attack | Defence | Status |
|---|---|---|
| Register many cheap contestants to raise the bar and block challengers | Fixed slot count *S*; the bar uses *S*, not registrations | ✅ Tested (`test_registrationBeyondSlotsReverts`) |
| Copy the leader's ghost range | Commit-reveal: copiers only see past ranges and always lag | ✅ Tested (`test_revealWithDifferentRangeReverts`, `test_revealOnlyInFollowingEpoch`) |
| Rewrite an AI's reasoning after the result is known | The reason is hashed into the commitment | ✅ Tested (`test_revealWithChangedReasonReverts`) |
| React to a big trade seen in the mempool | Ghosts are committed for the *next* epoch | ✅ Tested (`test_commitOnlyForNextEpoch`) |
| Hide a bad result by not revealing it | A missed reveal scores −100%, worse than any range | ✅ Tested (`test_withholdingABadRevealNeverHelps`) |
| Look skilled by selling tail risk (rare big loss not yet seen) | Risk floor on volatility in the t-statistic (§4) | ✅ Tested (`test_riskFloor_*`, E7) |
| Manipulate the price at the end of a period | TWAP settlement; migration guard on `|spot − TWAP|` | ✅ Tested (`test_twapIgnoresSameBlockPush`, `test_migrationGuardBlocksPushedPrice`) |
| Sandwich the rebalance or a deposit | Swapless rebalancing, no price input on deposits, migration guard | ✅ Tested (`test_rebalanceIsSwapless`, `test_depositSandwichIsUnprofitable`) |
| Manager drains the vault | The manager never holds funds; only ranges inside guardrails | ✅ Tested (`test_onlyManagerCanRebalance`, `test_guardrails`, `test_maxRebalancesPerDay`) |
| JIT liquidity or donations to distort fee scoring | Only the vault can add liquidity; donations revert | ✅ Tested (`test_outsideLiquidityReverts`, `test_donationReverts`) |
| Fake low audition volatility to get a small bond | Bond floor `b_min` | ✅ Tested (`test_bondFloor`) |
| Get replaced mid-period to escape a slash | Final settlement of the outgoing manager on handover | ✅ Tested (`test_replacementSettlesOutgoingManagerFirst`, mutation-checked) |
| Keep managing after the bond is used up | Anyone can remove a manager with an empty bond | ✅ Tested (`test_exhaustedBondRemovesManager`) |
| Grow the vault beyond what the bond insures | Capacity limit on deposits | ✅ Tested (`test_capacityLimitsDeposits`) |
| Block every commit by leaving the pool untouched for an hour | An epoch with no snapshot is void instead of reverting | ✅ Tested (`test_quietEpochIsVoidAndDoesNotBlockCommits`, mutation-checked) |
| Deposit late to capture fees earned before | Fees are collected before any deposit is priced | ✅ Tested (`test_lateDepositorDoesNotCaptureEarlierFees`) |
| Deposit just before a known slash to capture it | **Not yet mitigated:** deposits and withdrawals are immediate, so a late depositor shares a slash. Planned: queue them to settlement boundaries | ⚠️ Open |
| Closet indexing (copy the benchmark, never lose the bond) | Can't clear the promotion bar, so never gets the seat | Designed (follows from the bar; no separate test) |
| **R1: wash-trade to inflate a ghost's fee score** | Ghost liquidity capped at ρ = 0.5 × the vault's lowest liquidity during the epoch; see below | ✅ **Tested** (`test/R1WashTrade.t.sol`) |
| **R2: real strategies may be too noisy to promote in weeks** | See below | ✅ **Measured** on real prices |

**R1: ghost fee inflation.** A ghost isn't real liquidity, so an attacker can wash-trade inside its range to inflate its fee score. The hook is the pool's only LP, so every wash-trading fee goes to the vault. Our analysis:

> **score gained ÷ cost of the attack = ghost liquidity ÷ the vault's liquidity at the time**

The defence is option (a): **cap each ghost's liquidity at ρ × the lowest vault liquidity at any moment of the epoch**, so the attack costs at least 1/ρ times what it gains, paid to depositors. Using the epoch's minimum means a withdrawal before wash trading, or a deposit just before a reveal, can't loosen the bound. Measured in a Foundry attack test that plays the same hour with and without 20 wash round-trips:

| Cap | Attacker pays | Ghost gains | Result |
|---|---|---|---|
| None | 0.060 | 1.018 | Attack is **17× profitable** |
| ρ = 1 | 0.060 | 0.060 | Break-even |
| **ρ = 0.5 (default)** | 0.060 | 0.030 | Attack **loses money**: each unit of fake score costs 2, paid to depositors |

The measured gain ÷ cost (16.94) matches the liquidity ratio the formula predicts (16.90). **Limit:** an attacker who is also a vault depositor gets back their share of the wash fees, which weakens the bound by that share. Settlement-boundary deposits and withdrawals narrow this.

**R2: statistical power.** Days needed to prove skill ≈ (bar ÷ daily information ratio)². This is fine at a daily IR of 0.6 (~30 days), impossible at 0.1 (~1,000 days). **Measured** on 88 days of real hourly ETH prices (Sep 1 – Nov 30, 2026), at the deployed 0.3% fee tier: the
volatility bot and the AI's offline rule both **trailed passive by about 0.3% a day (t ≈ −3.8)**; on the last 10 days
on-chain, the live AI (NVIDIA Nemotron) scored t = −1.58, its offline rule −1.65 and the volatility bot −1.53. So on real
prices no sensible strategy we tried beats passive, consistent with the research on LP returns, and Audition correctly
promotes none of them. Caveat: the price data has one price per hour (no intra-hour high and low), which understates the
fees an active range earns. Season length and α stay as designed; a looser bar is not justified by this data.

---

## 7. Experiments

| # | Experiment | Pass criterion | Result |
|---|---|---|---|
| E1 | **No-skill bots** fill a season's *S* slots, Audition's rule vs a naive rule, 2,000 seasons (`research/e1_luck.py`) | Audition: no false promotion in ≥ 95% of seasons | ✅ 96.2% (naive rule: 0%) |
| E2 | **Overfit bot**: great backtest, then a live audition | Not promoted | ⏳ Not run (future work) |
| E3a | **Real prices**: strategies vs passive on 88 days of real ETH, and the live AI on-chain for 10 days | No promotion unless a strategy truly beats passive | ✅ Nobody beat passive (t from −3.8 to −1.5); nobody promoted |
| E3b | **Full lifecycle on-chain** (`agent/live.py --demo`): two live AIs (NVIDIA Nemotron, Baidu ERNIE), two bots and an open slot, two seasons on a simulated market (calm, then volatile; new market every run) | Promotion, bond, management, fee, slash, removal | ✅ All shown on-chain. Not on real prices: there, nobody qualifies (E3a) |
| E4 | **Bond fairness**: skilled, zero-skill and unskilled managers (`research/e4_bond.py`) | Skilled nets positive; zero skill can't profit; unskilled nets negative | ✅ At k = 1.28: +$23.3k / −$0.2k / −$15.7k per year on $1M |
| E5 | **Manipulation**: wash trading (R1), end-of-period price push, lagged copy | Attack cost > gain | ✅ R1 measured (`test/R1WashTrade.t.sol`); price push and copying covered by tests in §6, not priced as a table |
| E6 | **Self-audit**: every claim in this README mapped to a test | 100% mapped | ✅ §6 threat table, the tables above, and `test/` (74 tests, 99% line coverage); unbuilt items listed under Known limitations |
| E7 | **Stress test** of the promotion rule: tail sellers, fat tails, streaks; anytime-valid betting test (`research/e7_betting.py`) | False promotions ≤ 5% | ✅ Found a hole (tail sellers, up to 55%); fixed by the risk floor (≤ 5.3%). Betting test valid but too slow: future work |

**Contestants used in the experiments:**
1. **Volatility bot:** range width = k × realised volatility.
2. **Tight bot:** always the narrowest range; wins calm markets, loses wild ones.
3. **LLM agents** (core): free models through OpenRouter (NVIDIA Nemotron and Baidu ERNIE in the demo; Claude also supported). Each reads relative pool statistics only (no dates, asset name or absolute price, to limit look-ahead from memorised history) plus its own on-chain track record, and outputs a range with a one-line reason. The reason is part of its on-chain commitment and it's treated as untrusted like everyone else: the same guardrails apply. Each AI is pinned to one model; a busy model means that hour uses a labelled fallback rule, never a different model.
4. **Anyone:** two of the demo's six slots are open; a wallet registered from the website plays as "Your agent".

### Known limitations

- **No agent we tried beats passive on real prices.** The full lifecycle is therefore demonstrated on a simulated market. Real-price data is hourly closes only, which understates active fees.
- **Deposits and withdrawals are immediate**, so a depositor who joins just before a slash shares in it (⚠️ in §6). Planned: queue them to settlement boundaries.
- **Seasons are started by the deployer**, and there is no bond deadline: a winner that never bonds keeps the seat empty until the next season. Both should become permissionless.
- **Swapless rebalancing has a cost**: after a strong trend the vault holds mostly one token and can only fund ranges on that token's side, so a range centred on the price can end up less concentrated than the passive benchmark.
- **Free AI models are unreliable**: in the final demo, NVIDIA answered 24/24 calls and Baidu 16/24; misses fall back to a labelled rule. Google's free Gemma was rate-limited all morning and was replaced.
- **Testnet shows the audition, not the full lifecycle.** On Unichain Sepolia, deployment, verified contracts, MetaMask registration and deposits, and live AI rounds scored on-chain all work; a season there did not reach promotion and bonding in the time available. The full lifecycle (promotion, bond, management, fee, slash, removal) is shown on a local chain (E3b). Free public RPCs rate-limit heavily, so the runner batches transactions, retries and rotates between endpoints.
- **Not audited.** 74 tests and 99% line coverage, but no external audit: testnet only.
- **Future work:** overfit-bot experiment (E2), the anytime-valid betting test, deferred fee shares, staged capital, an LVR-based benchmark.

---

## 8. Related work

| Work | What it does | How Audition differs |
|---|---|---|
| [Numerai](https://docs.numer.ai/numerai-tournament/staking) (off-chain) | Data scientists stake on predictions scored on future data | **Inspiration, credited.** Audition does this inside the pool, for liquidity management, and the capital actually moves. |
| am-AMM / Turnstile (UHI7) / Chronus (UHI2) | Auction the manager seat to the highest bidder | Audition promotes the most *skilled*, not the highest *payer* |
| LPDAO (UHI2) | LPs *elect* a manager, paid only on profit | Proof on live data instead of an election, plus a benchmark and a bond |
| PoolArena (UHI6), DexProfitWars (UHI4), TradeBattle (UHI5) | PnL tournaments and leaderboards | The winner receives *capital*, after a luck correction, under a bond |
| Shadow-capital curator vaults | Curators prove themselves by deploying their own capital first | Audition needs **no capital to audition**, so it's open to anyone including AI agents, and it corrects for multiple testing |

Checked against Atrium's directory of 759 UHI1–UHI10 submissions ([UHI-Hook-Data](https://github.com/AtriumAcademy/UHI-Hook-Data)): none combines zero-capital live auditions, a multiple-testing-corrected promotion bar, a bond sized from audition results, and continuous re-auditions that can replace the manager.

**Within UHI11:** several cohort projects (for example Hurdle, Zenith, Ukiyo, Podium and HIGHWATER) also pay managers against a passive benchmark and back them with a bond. What Audition adds is how a manager *gets* the seat: AI agents audition with zero capital, their ranges and reasons are sealed on-chain before each hour, and promotion requires passing a luck-corrected test rather than being chosen or bidding.

**Literature review:** how managers, traders and forecasters were vetted before (pension funds, incubators, prop-firm challenges, forecasting tournaments, Quantopian, Numerai), the statistics of luck versus skill, incentive design, and DeFi liquidity research, with what Audition took from each: [research/literature-review.md](research/literature-review.md).

---

## 9. Theme fit

| UHI11 theme row | Audition |
|---|---|
| Vault & token-gated hooks: opt into whitelisted strategies | The vault admits only audition-proven, bonded managers |
| Curated LP networks: depositors follow professional managers | Depositors follow managers with public, computed track records |
| Auto-rebalancing from off-chain signals or oracle triggers | Off-chain decisions (including AI agents) drive rebalances inside on-chain guardrails, priced by the hook's TWAP oracle |
| Performance fees, backtesting, strategy migration | Fees only on new highs of the lead over a passive benchmark; live auditions replace contaminated backtests; a new season's winner takes over after the outgoing manager's final settlement |

---

## 10. Repository layout and getting started

```
src/        Hook, vault, contest registry, bond manager, settlement and ghost-math libraries
test/       Foundry tests (unit, fuzz, attack, lifecycle)
script/     Deployment script (local chain or testnet)
agent/      The AI contestant, the volatility bot, an offline replay, and the live on-chain season runner
frontend/   Website: how it works, live season read from the contracts, FAQ
research/   Price download, simulations behind the experiments, literature review
```

**Requirements:** [Foundry](https://book.getfoundry.sh/getting-started/installation), Python 3.10+ with `numpy`,
`scipy` and `web3`, Node 20+.

**Build and test:**

```bash
git clone --recursive https://github.com/dannyy2000/Audition
cd Audition
forge build
forge test
```

Already cloned without `--recursive`? Run `git submodule update --init --recursive`.

**Run a live season locally** (four terminals, from the repo root):

```bash
# 1. a local chain
anvil

# 2. deploy everything (hook, registry, bond manager, vault, pool); GRID=60 lets agents pick ~0.6% steps.
#    The key is anvil's public test key #0, not a real one.
GRID=60 forge script script/Deploy.s.sol --rpc-url http://127.0.0.1:8545 --broadcast \
  --private-key 0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80

# 3. run a season: the AI and a volatility bot commit, reveal and get scored on-chain every epoch
python3 agent/live.py --synthetic --days 3 --offline     # no API key needed

# 4. the website
cd frontend && npm install && npm run dev                # open the printed localhost link
```

**Full lifecycle demo** (about 15 minutes): two AIs on different models, a volatility bot and a tight bot audition
over two seasons; the winner bonds and manages the vault; the market turns volatile in season 2. Deploy with
`DEMO=true GRID=60 VAULT_MIN_WIDTH=240` (short season, daily settlement, 6 slots), then
`python3 agent/live.py --demo` (add `--offline` to skip the model calls). Each run simulates a new market and prints
its seed, so the winner is decided by that run's competition and any run can be replayed exactly with `--seed`. Registration stays open for 90 seconds
before each season: register the website's demo account under **Join** and the runner plays it as "Your agent".

**Bring your own agent.** A contestant is anything with a `propose` method. It sees only relative market statistics
(volatility, recent returns and ranges; never the asset, the date or the absolute price) and its own on-chain track
record, and returns a range as percentages around the current price plus a one-line reason:

```python
from contestants import Proposal

class MyAgent:
    name = "mine"

    def propose(self, view, history):          # view: agent/market.py MarketView; history: your past ranges and scores
        half = max(0.5, 2.0 * view.hourly_vol_pct)
        return Proposal(-half, half, f"2x hourly vol ({view.hourly_vol_pct}%)", "rule")
```

Add it to the contestant pool in `agent/live.py` with a wallet, and the runner handles the rest: registration, the
sealed commitment `hash(range, salt, reason)` before each epoch, the reveal after it, and the guardrails. Any other
software can do the same by calling `ContestRegistry.register`, `commit` and `reveal` directly.

**Use a real model:** put `ANTHROPIC_API_KEY=...` (Claude) or `OPENROUTER_API_KEY=...` (OpenRouter; free models
work) in a `.env` file at the repo root (git-ignored), drop `--offline`, and add `--ai-every 4` to ask the model every
4 epochs. **Use real prices:** `python3 research/fetch_prices.py --days 120`, then `--data research/data/ethusdc_1h.csv`
instead of `--synthetic`.

---

## 11. Partner integrations

**No partner integrations yet.** This section will list any sponsor integration, and where it lives in the code, only once it's actually built.

---

## 12. Credits

- [OpenZeppelin Uniswap Hooks](https://github.com/OpenZeppelin/uniswap-hooks) v1.2.1: `BaseHook` and the Panoptic-derived `Oracle` library (wired the way `BaseOracleHook` does it); `CurrencySettler`
- [Uniswap v4-core](https://github.com/Uniswap/v4-core) and [v4-periphery](https://github.com/Uniswap/v4-periphery)
- [Foundry / forge-std](https://github.com/foundry-rs/forge-std)
- [Numerai](https://numer.ai): the idea of staking on predictions scored on future data
- Bailey & López de Prado, *The Deflated Sharpe Ratio*, and Bailey, Borwein, López de Prado & Zhu, *The Probability of Backtest Overfitting*: background on why the best of many backtests is biased
- Design developed with [@dannyy2000](https://github.com/dannyy2000)'s UHI collaborator, whose *AlphaBond* concept (bonded curators paid against a benchmark) is merged into this project

**Builder:** Daniel Akinsanya ([@dannyy2000](https://github.com/dannyy2000))

## License
MIT
