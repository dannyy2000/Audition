# Audition: Prove it, then bond it

**A Uniswap v4 hook vault where liquidity managers, human or AI, must prove on live data that they beat a passive LP position by more than luck, then post a bond, before they manage anyone's money.**

> Built for the Uniswap Hook Incubator (UHI11) Hookathon. Theme: *Active Management & Curated Liquidity.*
>
> **Status: in development** (Nov 16 to Dec 3, 2026). This README describes the full design. [`MILESTONES.md`](./MILESTONES.md) tracks what is actually built and tested so far.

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
| **2. Promotion** | A challenger takes over only when it beats the current manager by more than luck could explain | None yet |
| **3. Bond** | Before managing, the winner locks a bond sized from its own audition record | The manager's bond |
| **4. Live management** | Each period, performance is settled against a passive full-range LP benchmark. Outperformance earns a fee; underperformance beyond normal noise is paid to depositors from the bond. | Depositors are protected by the bond |
| **5. Never-ending competition** | Auditions continue. A clearly better challenger replaces the manager automatically. | |

It turns *"trust my backtest"* into ***"prove it live, then put money behind it."***

---

## 3. How it works

### 3.1 Components (planned)

| Contract | Responsibility |
|---|---|
| `AuditionHook` | Built on OpenZeppelin `BaseCustomAccounting` and `BaseOracleHook`. Owns the vault's real liquidity position, records a TWAP oracle, enforces manager guardrails and the migration guard. |
| `AuditionVault` | Depositor shares, a deposit and withdrawal queue processed at settlement, high-water mark, fee ledger |
| `ContestRegistry` | Seasons, entry stakes, commit-reveal of ghost ranges, daily paired scores, checkpoint tests, promotion |
| `BondManager` | Bond sizing, floor, capacity, tolerance band, slashing to depositors, release delay |
| `Settlement` | Library computing period performance against the benchmark |

### 3.2 Lifecycle

```
 ┌────────────┐  commit-reveal ghost   ┌──────────────┐  t-stat clears bar   ┌──────────────┐
 │  SEASON    │  ranges every hour     │  AUDITION    │  at a checkpoint     │  BOND WINDOW │
 │ S slots +  │ ─────────────────────► │ daily paired │ ───────────────────► │ winner posts │
 │ entry stake│                        │ scores vs    │                      │ bond (48h)   │
 └────────────┘                        │ incumbent    │                      └──────┬───────┘
                                       └──────────────┘                             │ migration guard
                                              ▲                                     ▼
                                              │  challengers keep auditioning  ┌──────────────┐
                                              └────────────────────────────────│ LIVE MANAGER │
                                                 replaced automatically        │ weekly settle│
                                                                               │ fee or slash │
                                                                               └──────────────┘
```

1. **Season opens.** A fixed number of contestant slots, e.g. *S* = 16, each with an entry stake. The incumbent starts as a passive full-range position, which is also the benchmark.
2. **Every epoch (1 hour):** contestants **commit** `hash(range, salt)` for the *next* epoch and **reveal** after it ends. Nobody can copy a leader's range in time, and nobody can react to a trade already in the mempool. A missed reveal scores as the worst case.
3. **Every day:** a keeper (anyone, for a tip) closes the day. Each ghost and the incumbent are scored on the same price path, and the paired difference `d = ghost − incumbent` is stored.
4. **Checkpoints (days 21, 28, 35, 42):** if a challenger's paired t-statistic clears the bar (§4), it's promoted provisionally.
5. **Bond window:** the winner posts its bond (§5). If it doesn't, the next qualified challenger takes the slot, or the incumbent stays.
6. **Migration:** at the next epoch boundary, behind the migration guard, the real position moves to the new manager's range.
7. **Live management:** the manager commits ranges within guardrails. Each period, settlement against the benchmark pays a performance fee or slashes the bond.
8. **Replacement:** the outgoing manager receives its remaining bond after a final settlement and a delay.

### 3.3 What a manager can and can't do

**The manager never holds funds.** It can only commit ranges, which execute at epoch boundaries inside guardrails:
- The range must contain the TWAP price.
- The range has a minimum width.
- There's a maximum number of changes per day.
- **Migration guard:** a move executes only if `|spot − TWAP| < δ`, so a manipulated block can't trigger it.
- **Swapless rebalancing:** the balanced part goes into the new range and the leftover token sits as a single-sided position next to the price. There's no market swap to sandwich.

### 3.4 Scoring and settlement
- **Prices** come from a time-weighted average (TWAP) recorded by the hook, never the spot price.
- **Benchmark:** a virtual passive full-range position with the same starting capital. It's credited with real fees via `StateLibrary.getFeeGrowthGlobals` and valued at the TWAP.
- **Live vault:** real fees via `StateLibrary.getFeeGrowthInside`, plus real holdings valued at the TWAP.
- **Ghosts:** see the open research question R1 in §6. How ghost fees are credited is the most security-sensitive design choice, and it's tested first.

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

**Early simulation** (random-return model; to be reproduced in Experiment E1):

| Rule | 100 no-skill bots over 42 epochs |
|---|---|
| A naive rule ("mean beats 1 standard error, checked every epoch") | **~54 of 100** bots "prove" skill at least once; fake winners in **every** season |
| Audition's rule | At least one false promotion in **~4%** of seasons |

---

## 5. The bond

**The bond** is sized from the challenger's own audition record:

```
Bond      = AUM × max(b_min, (z − k) × σ)
Capacity  = Bond / max(b_min, (z − k) × σ)
Slash     = min(Bond, max(0, −excess − k × σ × AUM))     → paid to depositors
Fee       = φ × positive excess above the high-water mark
```

| Symbol | Meaning | Example |
|---|---|---|
| σ | challenger's per-period excess-return volatility, measured in the audition | 1.5% / month |
| k | tolerance band, in σ units: no slash for normal noise | 0.67 |
| z | coverage level | 2.33 (~99%) |
| b_min | floor, so faked low volatility can't buy a tiny bond | 2% of AUM |
| φ | performance fee | 20% |

**Worked example:**
- $1,000,000 AUM, σ = 1.5% per month.
- Bond = (2.33 − 0.67) × 1.5% ≈ 2.5% → **$25,000**.
- Tolerance band = 0.67 × 1.5% ≈ 1% → **$10,000**.
- A month trailing the benchmark by $20,000 → **$10,000** slashed to depositors.
- A month beating it by $12,000 → **$2,400** fee.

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
| Register many cheap contestants to raise the bar and block challengers | Fixed slot count *S*; the bar uses *S*, not registrations | Designed |
| Copy the leader's ghost range | Commit-reveal: copiers only see past ranges and always lag | Designed |
| React to a big trade seen in the mempool | Ghosts are committed for the *next* epoch | Designed |
| Manipulate the price at the end of a period | TWAP settlement; migration guard on `|spot − TWAP|` | Designed |
| Sandwich the rebalance | Swapless rebalancing plus the migration guard | Designed |
| Manager drains the vault | The manager never holds funds; only ranges inside guardrails | Designed |
| Fake low audition volatility to get a small bond | Bond floor `b_min` | Designed |
| Deposit just before a known slash to capture it | Deposits and withdrawals queued to settlement boundaries; period snapshots | Designed |
| Closet indexing | Can't clear the promotion bar, so gets replaced | Designed |
| **R1: wash-trade to inflate a ghost's fee score** | See below | 🧪 **Testing first** |
| **R2: real strategies may be too noisy to promote in weeks** | See below | 🧪 **Measuring first** |

**R1: ghost fee inflation.** A ghost isn't real liquidity. If ghosts are credited with the pool's per-unit fee growth, an attacker can wash-trade through a small real position in the same range and recover most of the fees as an LP. Our analysis suggests:

> **cost of the attack ÷ score gained ≈ other LPs' in-range liquidity ÷ ghost liquidity**

The attacker's own liquidity cancels out. Two candidate defences will be compared in a Foundry attack test:
- **(a)** cap each ghost's liquidity at a fraction of the pool's **time-weighted** in-range liquidity, plus a minimum width, so the attack costs a multiple of what it gains
- **(b)** credit ghost fees from the TWAP price path instead of raw fee counters

**R2: statistical power.** Days needed to prove skill ≈ (bar ÷ daily information ratio)². This is fine at a daily IR of 0.6 (~30 days), impossible at 0.1 (~1,000 days). We measure the real daily IR of sensible strategies against passive on replayed ETH/USDC data before fixing season length and α. Because the bond insures depositors against a mistaken promotion, a looser bar may be justified, and that trade-off will be documented.

---

## 7. Experiments

| # | Experiment | Pass criterion |
|---|---|---|
| E1 | **100 random bots** audition for a season, Audition's rule vs a naive rule | Audition: no false promotion in ≥ 95% of seeds |
| E2 | **Overfit bot**: great backtest, then a live audition | Not promoted: *"backtest +X%, audition −Y%"* |
| E3 | **Real-data replay**: three strategies vs incumbent vs benchmark, full lifecycle | Promotion, bond, a fee, a slash and a migration, all on real prices |
| E4 | **Bond fairness**: skilled-but-noisy vs unskilled manager | The skilled manager isn't wrongly slashed on average; the unskilled one is |
| E5 | **Manipulation**: wash trading (R1), end-of-period price push, lagged copy | Attack cost > gain, published as a table |
| E6 | **Self-audit**: every claim in this README mapped to a test | 100% mapped |

**Contestants used in the experiments:**
1. **Volatility bot:** range width = k × realised volatility.
2. **Overfit bot:** parameters grid-searched on early history, then auditioned on later history.
3. **LLM agent** (stretch goal): reads pool statistics through tools and outputs a range with a one-line reason. It's logged, and treated as untrusted like everyone else.

---

## 8. Related work

| Work | What it does | How Audition differs |
|---|---|---|
| [Numerai](https://docs.numer.ai/numerai-tournament/staking) (off-chain) | Data scientists stake on predictions scored on future data | **Inspiration, credited.** Audition does this inside the pool, for liquidity management, and the capital actually moves. |
| am-AMM / Turnstile (UHI7) / Chronus (UHI2) | Auction the manager seat to the highest bidder | Audition promotes the most *skilled*, not the highest *payer* |
| LPDAO (UHI2) | LPs *elect* a manager, paid only on profit | Proof on live data instead of an election, plus a benchmark and a bond |
| PoolArena (UHI6), DexProfitWars (UHI4), TradeBattle (UHI5) | PnL tournaments and leaderboards | The winner receives *capital*, after a luck correction, under a bond |
| Shadow-capital curator vaults | Curators prove themselves by deploying their own capital first | Audition needs **no capital to audition**, so it's open to anyone including AI agents, and it corrects for multiple testing |

Checked against Atrium's directory of 759 UHI1–UHI10 submissions ([UHI-Hook-Data](https://github.com/AtriumAcademy/UHI-Hook-Data)): none combines zero-capital live auditions, a multiple-testing-corrected promotion bar, a bond sized from audition results, and automatic migration.

---

## 9. Theme fit

| UHI11 theme row | Audition |
|---|---|
| Vault & token-gated hooks: opt into whitelisted strategies | The vault admits only audition-proven, bonded managers |
| Curated LP networks: depositors follow professional managers | Depositors follow managers with public, computed track records |
| Auto-rebalancing from off-chain signals or oracle triggers | Off-chain decisions (including AI agents) drive rebalances inside on-chain guardrails, priced by the hook's TWAP oracle |
| Performance fees, backtesting, strategy migration | Fees above a passive benchmark and a high-water mark; live auditions replace contaminated backtests; migration is automatic |

---

## 10. Repository layout and getting started

```
src/        Hook and vault contracts
test/       Foundry tests (unit, fuzz, attack, lifecycle)
script/     Deployment scripts
research/   Data pulls and simulations behind the experiments
```

**Requirements:** [Foundry](https://book.getfoundry.sh/getting-started/installation)

```bash
git clone --recursive https://github.com/dannyy2000/Audition
cd Audition
forge build
forge test
```

Already cloned without `--recursive`? Run `git submodule update --init --recursive`.

---

## 11. Partner integrations

**No partner integrations yet.** This section will list any sponsor integration, and where it lives in the code, only once it's actually built.

---

## 12. Credits

- [OpenZeppelin Uniswap Hooks](https://github.com/OpenZeppelin/uniswap-hooks) v1.2.1: `BaseHook`, `BaseCustomAccounting`, `BaseOracleHook` (Panoptic-derived oracle)
- [Uniswap v4-core](https://github.com/Uniswap/v4-core) and [v4-periphery](https://github.com/Uniswap/v4-periphery)
- [Foundry / forge-std](https://github.com/foundry-rs/forge-std)
- [Numerai](https://numer.ai): the idea of staking on predictions scored on future data
- Bailey & López de Prado, *The Deflated Sharpe Ratio*, and Bailey, Borwein, López de Prado & Zhu, *The Probability of Backtest Overfitting*: background on why the best of many backtests is biased
- Design developed with [@dannyy2000](https://github.com/dannyy2000)'s UHI collaborator, whose *AlphaBond* concept (bonded curators paid against a benchmark) is merged into this project

**Builder:** Daniel Akinsanya ([@dannyy2000](https://github.com/dannyy2000))

## License
MIT
