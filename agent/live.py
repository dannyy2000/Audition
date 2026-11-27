"""Run an audition season on a deployed Audition stack (local anvil), with the AI agent as a live contestant.

Each epoch (one hour):
  1. every contestant reveals last epoch's sealed range; the registry scores it on the spot
  2. every contestant decides its range for the next epoch and commits hash(range, salt, reason)
  3. the market account drives the pool along the price path (open -> low/high -> close) with real swaps
  4. once a day's reveal windows have passed, the day is closed and the promotion test runs
  5. the chain is fast-forwarded to the next epoch

The AI only ever sees relative statistics of past candles, and its feedback ("how did my last ranges do") is read
from the registry's on-chain scores. Every decision is logged with its transaction hash for the frontend.

Usage (after `anvil` and `forge script script/Deploy.s.sol ... --broadcast`, see script/Deploy.s.sol):
  python3 agent/live.py --synthetic --days 3 --offline        # pipeline check, no API calls
  python3 agent/live.py --synthetic --days 2 --ai-every 4     # AI via the key in .env, every 4 hours
  python3 agent/live.py --data research/data/ethusdc_1h.csv --days 21 --ai-every 24
"""

from __future__ import annotations

import argparse
import json
import math
import os
import sys
import time

sys.path.insert(0, os.path.dirname(__file__))

from web3 import Web3  # noqa: E402
from web3.exceptions import ContractLogicError  # noqa: E402

from contestants import AIRanger, Guardrails, Proposal, VolatilityBot, load_dotenv, to_ticks  # noqa: E402
from market import load_candles, market_view, synthetic_candles, tick_to_price  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOOKBACK = 24
MIN_SQRT_PRICE = 4295128739
MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342
WAD = 10**18
# Anvil's default accounts 1 and 2 (public test keys; account 0 is the deployer / market).
CONTESTANT_ACCOUNTS = {
    "ai": "0x70997970C51812dc3A010C7d01b50e0d17dc79C8",
    "volbot": "0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC",
}


def abi(name: str) -> list:
    with open(os.path.join(ROOT, "out", f"{name}.sol", f"{name}.json")) as f:
        return json.load(f)["abi"]


class Chain:
    def __init__(self, rpc: str, deployment: dict):
        self.w3 = Web3(Web3.HTTPProvider(rpc))
        if not self.w3.is_connected():
            sys.exit(f"cannot reach {rpc}: start anvil and deploy first (see script/Deploy.s.sol)")
        self.d = deployment
        c = self.w3.eth.contract
        self.hook = c(address=deployment["hook"], abi=abi("AuditionHook"))
        self.registry = c(address=deployment["registry"], abi=abi("ContestRegistry"))
        self.router = c(address=deployment["swapRouter"], abi=abi("PoolSwapTest"))
        self.market = self.w3.eth.accounts[0]
        self.key = (deployment["token0"], deployment["token1"], 3000, 60, deployment["hook"])
        pool_id = Web3.keccak(self.w3.codec.encode(["address", "address", "uint24", "int24", "address"], self.key))
        # v4 StateLibrary: pool state lives at keccak256(poolId, POOLS_SLOT = 6); its low 160 bits are sqrtPriceX96.
        self.slot0 = Web3.keccak(pool_id + (6).to_bytes(32, "big"))
        self.manager = self.w3.eth.contract(
            address=deployment["poolManager"],
            abi=[{"name": "extsload", "type": "function", "stateMutability": "view",
                  "inputs": [{"name": "slot", "type": "bytes32"}], "outputs": [{"name": "", "type": "bytes32"}]}],
        )
        self.epoch_length = deployment["epochLength"]

    def send(self, fn, sender: str, value: int = 0) -> str:
        tx = fn.transact({"from": sender, "value": value})
        receipt = self.w3.eth.wait_for_transaction_receipt(tx)
        if receipt.status != 1:
            raise RuntimeError(f"transaction failed: {tx.hex()}")
        return tx.hex()

    def tick(self) -> int:
        return self.hook.functions.twapTick(0).call()

    def epoch(self) -> int:
        return self.hook.functions.currentEpoch().call()

    def sqrt_price(self) -> int:
        word = self.manager.functions.extsload(self.slot0).call()
        return int.from_bytes(word, "big") & ((1 << 160) - 1)

    def swap_to(self, tick: int) -> None:
        limit = int(math.sqrt(1.0001**tick) * 2**96)
        limit = max(MIN_SQRT_PRICE + 1, min(MAX_SQRT_PRICE - 1, limit))
        cur = self.sqrt_price()
        if limit == cur:
            return
        zero_for_one = limit < cur
        params = (zero_for_one, -(10**24), limit)  # exact input, stops at the price limit
        self.send(self.router.functions.swap(self.key, params, (False, False), b""), self.market)

    def next_epoch(self) -> None:
        start = self.hook.functions.epochStart(self.epoch() + 1).call()
        now = self.w3.eth.get_block("latest")["timestamp"]
        self.w3.provider.make_request("evm_increaseTime", [max(1, start - now)])
        self.w3.provider.make_request("evm_mine", [])


def main() -> None:
    ap = argparse.ArgumentParser()
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--data", help="CSV of hourly candles")
    src.add_argument("--synthetic", action="store_true", help="random-walk prices")
    ap.add_argument("--days", type=int, default=3)
    ap.add_argument("--ai-every", type=int, default=1, help="ask the model every N epochs; hold the range between")
    ap.add_argument("--offline", action="store_true", help="never call the model API")
    ap.add_argument("--rpc", default="http://127.0.0.1:8545")
    ap.add_argument("--deployment", default=os.path.join(ROOT, "deployments", "31337.json"))
    ap.add_argument("--log", default=os.path.join(ROOT, "agent", "logs", "live.jsonl"))
    args = ap.parse_args()
    load_dotenv(os.path.join(ROOT, ".env"))

    with open(args.deployment) as f:
        chain = Chain(args.rpc, json.load(f))
    reg = chain.registry
    epochs_per_day = reg.functions.EPOCHS_PER_DAY().call()
    start_epoch = reg.functions.START_EPOCH().call()
    rails = Guardrails(grid=chain.hook.functions.GRID_SPACING().call(), min_width=reg.functions.MIN_WIDTH().call())

    epochs = args.days * epochs_per_day
    total = LOOKBACK + start_epoch + epochs + 2
    candles = synthetic_candles(total) if args.synthetic else load_candles(args.data)[-total:]
    if len(candles) < total:
        sys.exit(f"need {total} candles, have {len(candles)}")
    p0 = candles[LOOKBACK - 1].close  # the pool starts at tick 0 = this price

    def pool_tick(price: float) -> int:
        return round(math.log(price / p0) / math.log(1.0001))

    ai = AIRanger(offline=True if args.offline else None)
    contestants = {"ai": ai, "volbot": VolatilityBot()}
    print(f"price source: {'synthetic random walk' if args.synthetic else args.data}")
    print(f"ai: {ai.provider}" + (f" ({ai.model}), asked every {args.ai_every} epoch(s)" if ai.model else " stand-in"))
    print(f"guardrails: grid {rails.grid} ticks, min width {rails.min_width} ticks")

    # Register (registration closes when the season starts).
    if chain.epoch() >= start_epoch:
        sys.exit("registration is closed: the season already started. Redeploy (restart anvil, run Deploy.s.sol).")
    stake = reg.functions.ENTRY_STAKE().call()
    for name, addr in CONTESTANT_ACCOUNTS.items():
        if not reg.functions.isContestant(addr).call():
            chain.send(reg.functions.register(), addr, stake)
            print(f"registered {name} ({addr})")

    os.makedirs(os.path.dirname(args.log), exist_ok=True)
    log = open(args.log, "w")
    pending: dict[str, dict[int, tuple]] = {n: {} for n in contestants}  # epoch -> (lower, upper, salt, reason, p)
    history: dict[str, list[dict]] = {n: [] for n in contestants}
    held: Proposal | None = None
    asked = 0

    # Epoch e of the season replays candle LOOKBACK + e. The epoch before the season only commits.
    while chain.epoch() < start_epoch - 1:
        chain.next_epoch()
    t0 = time.time()
    last_epoch = start_epoch + epochs - 1  # last scored epoch; it is revealed (and its day closed) one epoch later
    for step in range(epochs + 3):
        cur = chain.epoch()
        idx = LOOKBACK + cur

        # 1. Reveal last epoch's range.
        for name, addr in CONTESTANT_ACCOUNTS.items():
            c = pending[name].pop(cur - 1, None)
            if c is None:
                continue
            lower, upper, salt, reason, p = c
            tx = chain.send(reg.functions.reveal(cur - 1, lower, upper, salt, reason), addr)
            ret = reg.functions.ghostReturnWad(addr, cur - 1).call() / WAD
            inc = reg.functions.epochScores(cur - 1).call()[0] / WAD
            rec = {
                "type": "reveal", "contestant": name, "epoch": cur - 1, "lower_tick": lower, "upper_tick": upper,
                "reason": reason, "source": p.source, "return_pct": round(100 * ret, 4),
                "incumbent_pct": round(100 * inc, 4), "excess_pct": round(100 * (ret - inc), 4), "tx": tx,
            }
            history[name].append({"lower_pct": p.lower_pct, "upper_pct": p.upper_pct, "excess_pct": rec["excess_pct"]})
            log.write(json.dumps(rec) + "\n")

        # 4. Close any finished day (needs the reveal window after its last epoch to have passed).
        while True:
            try:
                reg.functions.closeDay().call({"from": chain.market})
            except ContractLogicError:
                break
            chain.send(reg.functions.closeDay(), chain.market)
            day = reg.functions.daysClosed().call()
            line = []
            for name, addr in CONTESTANT_ACCOUNTS.items():
                d = reg.functions.dailyScoreWad(addr, day - 1).call() / WAD
                t = reg.functions.tStatWad(addr).call() / WAD
                line.append(f"{name}: d={100 * d:+.3f}% t={t:+.2f}")
                log.write(json.dumps({"type": "day", "contestant": name, "day": day, "daily_pct": round(100 * d, 4),
                                      "t_stat": round(t, 3)}) + "\n")
            promoted = reg.functions.promoted().call()
            print(f"day {day:>2} closed  " + "  ".join(line)
                  + (f"  PROMOTED {promoted}" if int(promoted, 16) else ""))

        if cur > last_epoch + 1:  # the last day closes once its final reveal window (epoch last + 1) has passed
            break
        if cur > last_epoch:
            chain.next_epoch()
            continue

        # 2. Commit a sealed range for the next epoch, decided from candles up to now.
        view = market_view(candles, idx + 1, LOOKBACK)
        price_rel = tick_to_price(chain.tick())
        for name, agent in contestants.items() if cur + 1 <= last_epoch else ():
            if name == "ai" and not ai.offline and held is not None and step % args.ai_every:
                p = Proposal(held.lower_pct, held.upper_pct, f"held: {held.reason}"[:200], "held")
            else:
                p = agent.propose(view, history[name])
                if name == "ai":
                    held, asked = p, asked + (0 if ai.offline else 1)
            lower, upper = to_ticks(p, price_rel, rails)
            salt = os.urandom(32)
            commitment = reg.functions.commitmentFor(
                CONTESTANT_ACCOUNTS[name], cur + 1, lower, upper, salt, p.reason
            ).call()
            tx = chain.send(reg.functions.commit(cur + 1, commitment), CONTESTANT_ACCOUNTS[name])
            pending[name][cur + 1] = (lower, upper, salt, p.reason, p)
            log.write(json.dumps({"type": "commit", "contestant": name, "epoch": cur + 1, "commitment": commitment.hex(),
                                  "tx": tx}) + "\n")

        # 3. The market trades through this epoch's candle.
        c = candles[idx]
        for price in c.path()[1:]:
            chain.swap_to(pool_tick(price))
        log.flush()

        # 5. Next epoch.
        chain.next_epoch()

    log.close()
    print(f"\n{epochs} epochs in {time.time() - t0:.0f}s; model calls: {asked}; log: {args.log}")
    for name, addr in CONTESTANT_ACCOUNTS.items():
        print(f"  {name:<7} t = {reg.functions.tStatWad(addr).call() / WAD:+.2f}")


if __name__ == "__main__":
    main()
