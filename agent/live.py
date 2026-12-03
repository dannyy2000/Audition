"""Run audition seasons on a deployed Audition stack (local anvil), with the AI agent as a live contestant.

Each epoch (one hour):
  1. every contestant reveals last epoch's sealed range; the registry scores it on the spot
  2. finished days are closed and the promotion test runs; a promoted contestant posts its bond and takes over
  3. every contestant decides its range for the next epoch and commits hash(range, salt, reason)
  4. if a contestant manages the vault, it moves the real vault to its current range idea (inside the guardrails)
  5. the market account drives the pool along the price path (open -> low/high -> close) with real swaps
  6. once a settlement period has passed, the vault is settled against the passive benchmark (fee or slash)
  7. the chain is fast-forwarded to the next epoch
After a season, `--seasons 2` deploys and connects the next season: auditions continue, and a better challenger can
replace the manager (after the outgoing manager's final settlement).

The AI only ever sees relative statistics of past candles, and its feedback ("how did my last ranges do") is read
from the registry's on-chain scores. Every decision is logged with its transaction hash.

Usage (after `anvil` and `forge script script/Deploy.s.sol ... --broadcast`, see script/Deploy.s.sol):
  python3 agent/live.py --synthetic --days 3 --offline        # pipeline check, no API calls
  python3 agent/live.py --synthetic --days 2 --ai-every 4     # AI via the key in .env, every 4 hours
  python3 agent/live.py --data research/data/ethusdc_1h.csv --days 10 --ai-every 6
  python3 agent/live.py --demo --ai-every 6                   # full lifecycle; deploy with DEMO=1 (see Deploy.s.sol)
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
from web3.exceptions import ContractCustomError, ContractLogicError  # noqa: E402
from web3.logs import DISCARD  # noqa: E402

from contestants import AIRanger, Guardrails, Proposal, TightBot, VolatilityBot, load_dotenv, to_ticks  # noqa: E402
from market import load_candles, market_view, range_candles, synthetic_candles, tick_to_price  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
LOOKBACK = 24
MIN_SQRT_PRICE = 4295128739
MAX_SQRT_PRICE = 1461446703485210103287273052203988822378723970342
WAD = 10**18
ZERO = "0x0000000000000000000000000000000000000000"
# Anvil's default accounts 1-3 and 5 (public test keys; account 0 is the deployer / market / keeper, account 4 is the
# website's demo depositor).
ACCOUNTS = {
    "ai": "0x70997970C51812dc3A010C7d01b50e0d17dc79C8",
    "volbot": "0x3C44CdDdB6a900fa2b585dd299e03d12FA4293BC",
    "tight": "0x90F79bf6EB2c4f870365E785982E1f101E93b906",
    "ai2": "0x9965507D1a55bcC2695C58ba16FB37d819B0A4dc",
    # The website's demo account: if someone registers it from the website, the runner plays for it as "your agent".
    "guest": "0x15d34AAf54267DB7D7c367839AAf71A00a2C6A65",
}
REVERTS = (ContractLogicError, ContractCustomError)


def artifact(name: str) -> dict:
    with open(os.path.join(ROOT, "out", f"{name}.sol", f"{name}.json")) as f:
        return json.load(f)


def abi(name: str) -> list:
    return artifact(name)["abi"]


class Chain:
    def __init__(self, rpc: str, deployment: dict):
        from requests.exceptions import ConnectionError as ReqConnectionError, HTTPError, Timeout
        from web3.providers.rpc.utils import ExceptionRetryConfiguration

        # Public RPCs rate-limit (HTTP 429): retry reads with backoff instead of crashing.
        # Short, capped retries: a refused request (HTTP 429) must not stall a round for minutes.
        retry = ExceptionRetryConfiguration(errors=(ReqConnectionError, HTTPError, Timeout), retries=4, backoff_factor=0.25)
        # Several RPCs (comma-separated) let a public-chain run switch provider when one rate-limits (HTTP 429).
        self.providers = [
            Web3.HTTPProvider(u.strip(), exception_retry_configuration=retry, request_kwargs={"timeout": 20})
            for u in rpc.split(",") if u.strip()
        ]
        self.w3 = Web3(self.providers[0])
        if not self.w3.is_connected():
            sys.exit(f"cannot reach {rpc}: start anvil and deploy first (see script/Deploy.s.sol)")
        self.d = deployment
        c = self.w3.eth.contract
        self.hook = c(address=deployment["hook"], abi=abi("AuditionHook"))
        self.vault = c(address=deployment["vault"], abi=abi("AuditionVault"))
        self.bonds = c(address=deployment["bondManager"], abi=abi("BondManager"))
        self.token1 = c(address=deployment["token1"], abi=abi("MockERC20"))
        self.router = c(address=deployment["swapRouter"], abi=abi("PoolSwapTest"))
        self.local = self.w3.eth.chain_id == 31337
        if self.local:
            self.market = self.w3.eth.accounts[0]
        else:
            self._setup_public_chain()
        self.key = (deployment["token0"], deployment["token1"], 3000, 60, deployment["hook"])
        pool_id = Web3.keccak(self.w3.codec.encode(["address", "address", "uint24", "int24", "address"], self.key))
        # v4 StateLibrary: pool state lives at keccak256(poolId, POOLS_SLOT = 6); its low 160 bits are sqrtPriceX96.
        self.slot0 = Web3.keccak(pool_id + (6).to_bytes(32, "big"))
        self.manager = c(
            address=deployment["poolManager"],
            abi=[{"name": "extsload", "type": "function", "stateMutability": "view",
                  "inputs": [{"name": "slot", "type": "bytes32"}], "outputs": [{"name": "", "type": "bytes32"}]}],
        )

    def _setup_public_chain(self) -> None:
        """On a public chain (testnet) nothing is unlocked: the market/keeper and "your agent" use TESTNET_PRIVATE_KEY,
        and each other contestant gets its own small wallet (keys kept in git-ignored agent/.testnet-keys.json),
        funded with a little of the market wallet's ETH for gas and the entry stake."""
        from eth_account import Account
        from web3.middleware import SignAndSendRawMiddlewareBuilder

        key = os.environ.get("TESTNET_PRIVATE_KEY")
        if not key:
            sys.exit("TESTNET_PRIVATE_KEY is not set in .env")
        market = Account.from_key(key)
        path = os.path.join(ROOT, "agent", ".testnet-keys.json")
        keys = json.load(open(path)) if os.path.exists(path) else {}
        for name in ("ai", "ai2", "volbot", "tight"):
            keys.setdefault(name, Account.create().key.hex())
        with open(path, "w") as f:
            json.dump(keys, f)
        os.chmod(path, 0o600)
        accounts = [market] + [Account.from_key(k) for k in keys.values()]
        self.w3.middleware_onion.inject(SignAndSendRawMiddlewareBuilder.build(accounts), layer=0)
        self.market = market.address
        for name, k in keys.items():
            ACCOUNTS[name] = Account.from_key(k).address
        ACCOUNTS["guest"] = market.address  # "your agent": your own wallet, registered from the website

    def fund_contestants(self, names, stake: int) -> None:
        """Public chain: top up each contestant wallet so it can pay the entry stake and its gas."""
        if self.local:
            return
        have = self.w3.eth.get_balance(self.market)
        if have < Web3.to_wei(0.001, "ether"):
            sys.exit(f"the market wallet {self.market} has only {Web3.from_wei(have, 'ether')} ETH: get test ETH from a "
                     "Unichain Sepolia faucet (about 0.005 is plenty for a season) and run again")
        need = stake + Web3.to_wei(0.00005, "ether")  # the stake plus gas for a season of commits and reveals
        for name in names:
            addr = ACCOUNTS[name]
            if addr == self.market:
                continue
            bal = self.w3.eth.get_balance(addr)
            if bal < need:
                tx = self.w3.eth.send_transaction({"from": self.market, "to": addr, "value": need - bal})
                self.w3.eth.wait_for_transaction_receipt(tx)

    def registry(self, address: str | None = None):
        address = address or self.bonds.functions.registry().call()
        return self.w3.eth.contract(address=address, abi=abi("ContestRegistry"))

    def send(self, fn, sender: str, value: int = 0):
        for attempt in range(8):
            try:
                return self._send(fn, sender, value)
            except Exception as e:  # a rate-limited send was rejected, not sent: wait and retry
                if "429" not in str(e) or attempt == 7:
                    raise
                self.rotate()
                time.sleep(1 + attempt)

    def _send(self, fn, sender: str, value: int = 0):
        # 50% gas headroom: some calls (e.g. a final settlement on handover) do more work if the clock has moved on
        # between the gas estimate and the transaction itself.
        gas = fn.estimate_gas({"from": sender, "value": value})
        tx = fn.transact({"from": sender, "value": value, "gas": gas * 3 // 2})
        receipt = self.w3.eth.wait_for_transaction_receipt(tx)
        if receipt.status != 1:
            raise RuntimeError(f"transaction failed: {tx.hex()}")
        return receipt

    def rotate(self) -> None:
        """Switch to the next RPC provider (if more than one was given)."""
        if len(self.providers) > 1:
            i = self.providers.index(self.w3.provider) if self.w3.provider in self.providers else 0
            self.w3.provider = self.providers[(i + 1) % len(self.providers)]

    def send_many(self, calls):
        """Send one transaction per (fn, sender) without waiting in between (each sender is its own wallet, so their
        nonces don't collide), then wait for all of them. Returns a receipt or the exception, per call."""
        sent = []
        for fn, sender in calls:
            for attempt in range(6):
                try:
                    gas = fn.estimate_gas({"from": sender})
                    sent.append(fn.transact({"from": sender, "gas": gas * 3 // 2}))
                    break
                except Exception as e:  # noqa: BLE001 - reported per call
                    if "429" in str(e) and attempt < 5:  # rate-limited: switch provider, wait briefly, retry
                        self.rotate()
                        time.sleep(1 + attempt)
                        continue
                    sent.append(e)
                    break
        out = []
        for tx in sent:
            if isinstance(tx, Exception):
                out.append(tx)
                continue
            try:
                receipt = self.w3.eth.wait_for_transaction_receipt(tx)
                out.append(receipt if receipt.status == 1 else RuntimeError(f"transaction failed: {tx.hex()}"))
            except Exception as e:  # noqa: BLE001
                out.append(e)
        return out

    def read_at(self, call, block: int):
        """Read a value as of `block`: on a public RPC some nodes may not have that block yet, so retry briefly."""
        for attempt in range(20):
            try:
                return call.call(block_identifier=block)
            except Exception:  # noqa: BLE001 - node behind: try again
                if attempt == 19:
                    raise
                time.sleep(0.5)

    def wait_for_block(self, block: int) -> None:
        """Read-after-write: a public RPC is several nodes that are not all at the same block, so before reading what a
        transaction changed, wait until the node answering us has that block (several confirmations in a row)."""
        if self.local:
            return
        seen = 0
        for _ in range(60):
            if self.w3.eth.block_number >= block:
                seen += 1
                if seen >= 3:
                    return
            else:
                seen = 0
            time.sleep(0.5)

    def now(self) -> int:
        return self.w3.eth.get_block("latest")["timestamp"]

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
        params = (limit < cur, -(10**24), limit)  # exact input, stops at the price limit
        try:
            self.send(self.router.functions.swap(self.key, params, (False, False), b""), self.market)
        except (RuntimeError, *REVERTS):
            pass  # a stale price read on a lagging public RPC: skip this one market trade

    def next_epoch(self) -> None:
        start = self.hook.functions.epochStart(self.epoch() + 1).call()
        if self.local:  # local chain: fast-forward
            self.w3.provider.make_request("evm_increaseTime", [max(1, start - self.now())])
            self.w3.provider.make_request("evm_mine", [])
            return
        # Public chain: time can't be skipped, so wait for the next epoch to begin.
        while self.now() < start + 2:
            time.sleep(min(15, max(1, start + 2 - self.now())))

    def deploy_next_season(self, previous, start_epoch: int):
        """Deploy a registry for the next season with the same rules, starting at `start_epoch`."""
        r = previous.functions
        n_checkpoints = 0
        days, bars = [], []
        while True:
            try:
                days.append(r.checkpointDays(n_checkpoints).call())
                bars.append(r.barsWad(n_checkpoints).call())
                n_checkpoints += 1
            except REVERTS:
                break
        config = (
            r.SLOTS().call(), start_epoch, r.EPOCHS_PER_DAY().call(), r.CAPITAL().call(), r.ENTRY_STAKE().call(),
            r.MIN_WIDTH().call(), r.LIQUIDITY_CAP_WAD().call(), r.MIN_DAILY_SD_WAD().call(), days, bars,
        )
        art = artifact("ContestRegistry")
        factory = self.w3.eth.contract(abi=art["abi"], bytecode=art["bytecode"]["object"])
        receipt = self.send(factory.constructor(self.d["hook"], config), self.market)
        return self.registry(receipt.contractAddress)


class Runner:
    def __init__(self, chain: Chain, candles, p0: float, contestants: dict, args, log):
        self.chain, self.candles, self.p0, self.contestants, self.args, self.log = (
            chain, candles, p0, contestants, args, log
        )
        self.history: dict[str, list[dict]] = {n: [] for n in contestants}
        self.latest: dict[str, Proposal] = {}
        self.held: dict[str, Proposal] = {}  # each live AI's last model answer, reused between calls
        self.guest = VolatilityBot(k=2.0)  # the strategy "your agent" plays if a guest registers from the website
        self.asked = 0
        self.step = 0
        v = chain.vault.functions
        self.period = v.PERIOD().call()
        self.vault_min_width = v.MIN_WIDTH().call()
        self.twap_window = v.TWAP_WINDOW().call()
        self.spacing = 60

    def write(self, rec: dict) -> None:
        rec.setdefault("t", time.strftime("%H:%M:%S"))  # wall-clock time, to spot stalls on a public chain
        self.log.write(json.dumps(rec) + "\n")
        self.log.flush()

    def pool_tick(self, price: float) -> int:
        return round(math.log(price / self.p0) / math.log(1.0001))

    def name_of(self, address: str) -> str | None:
        return next((n for n, a in ACCOUNTS.items() if a.lower() == address.lower() and n in self.contestants), None)

    # -- season -------------------------------------------------------------------------------------------------

    def run_season(self, reg, season: int, days: int | None) -> None:
        chain = self.chain
        r = reg.functions
        start_epoch = r.START_EPOCH().call()
        epochs_per_day = r.EPOCHS_PER_DAY().call()
        days = days or r.SEASON_DAYS().call()
        rails = Guardrails(grid=chain.hook.functions.GRID_SPACING().call(), min_width=r.MIN_WIDTH().call())
        print(f"\n== season {season}: registry {reg.address}, {days} days, checkpoints "
              f"{[r.checkpointDays(i).call() for i in range(4)]}")

        if chain.epoch() >= start_epoch and not all(r.isContestant(ACCOUNTS[n]).call() for n in self.contestants):
            sys.exit("registration is closed: the season already started. Redeploy (restart anvil, run Deploy.s.sol).")
        stake = r.ENTRY_STAKE().call()
        chain.fund_contestants(self.contestants, stake)
        for name in self.contestants:
            if not r.isContestant(ACCOUNTS[name]).call():
                chain.send(r.register(), ACCOUNTS[name], stake)
        if self.args.registration_wait:
            print(f"registration open for {self.args.registration_wait}s: anyone can register on the website "
                  f"({r.contestantCount().call()}/{r.SLOTS().call()} slots taken)")
            time.sleep(self.args.registration_wait)
        if not chain.local and chain.epoch() < start_epoch - 1:
            print(f"public chain: registration stays open until epoch {start_epoch}; waiting in real time "
                  f"(now epoch {chain.epoch()}). Register your wallet on the website to play as 'your agent'.")
        while chain.epoch() < start_epoch - 1:
            chain.next_epoch()
        if r.isContestant(ACCOUNTS["guest"]).call() and "guest" not in self.contestants:
            self.contestants["guest"] = self.guest
            self.history["guest"] = []
            print("a guest registered from the website: the runner plays for it as 'your agent'")
        print("registered: " + ", ".join(self.contestants))
        self.write({"type": "season", "season": season, "registry": reg.address, "start_epoch": start_epoch})

        pending: dict[str, dict[int, tuple]] = {n: {} for n in self.contestants}
        last_epoch = start_epoch + days * epochs_per_day - 1
        while True:
            cur = chain.epoch()
            self.reveal(reg, cur, pending)
            self.close_days(reg)
            if cur > last_epoch + 1:  # the last day closes once its final reveal window (epoch last + 1) has passed
                break
            if cur <= last_epoch - 1:
                self.commit(reg, cur, pending, rails)
            # Catch a promotion even if the read right after closing the day was stale (public RPC lag).
            promoted = r.promoted().call()
            if promoted != ZERO:
                self.post_bond(promoted)
            if cur <= last_epoch:
                self.manage(cur)
                for price in self.candles[LOOKBACK + cur - self.base].path()[1:]:
                    chain.swap_to(self.pool_tick(price))
            self.maybe_settle()
            # Only wait if this round finished inside its own epoch. If it ran over into the next epoch, start that
            # round now: waiting for the epoch after would skip a round, and everyone would miss a reveal.
            if chain.epoch() == cur:
                chain.next_epoch()
            self.step += 1

    def reveal(self, reg, cur: int, pending) -> None:
        r = reg.functions
        todo = [(n, pending[n].pop(cur - 1)) for n in self.contestants if cur - 1 in pending[n]]
        results = self.chain.send_many(
            [(r.reveal(cur - 1, c[0], c[1], c[2], c[3]), ACCOUNTS[n]) for n, c in todo]
        )
        for (name, (lower, upper, salt, reason, p)), res in zip(todo, results):
            if isinstance(res, Exception):  # e.g. the epoch moved on (slow public chain): this reveal is missed
                print(f"   {name}: reveal for epoch {cur - 1} failed ({str(res)[:60]}); it counts as missed")
                self.write({"type": "missed", "contestant": name, "epoch": cur - 1, "what": "reveal"})
                continue
            ret = self.chain.read_at(r.ghostReturnWad(ACCOUNTS[name], cur - 1), res.blockNumber) / WAD
            inc = self.chain.read_at(r.epochScores(cur - 1), res.blockNumber)[0] / WAD
            excess = round(100 * (ret - inc), 4)
            self.history[name].append({"lower_pct": p.lower_pct, "upper_pct": p.upper_pct, "excess_pct": excess})
            self.write({
                "type": "reveal", "contestant": name, "epoch": cur - 1, "lower_tick": lower, "upper_tick": upper,
                "reason": reason, "source": p.source, "return_pct": round(100 * ret, 4),
                "incumbent_pct": round(100 * inc, 4), "excess_pct": excess, "tx": res.transactionHash.hex(),
            })

    def _decide(self, cur: int):
        """Every contestant's proposal for epoch cur + 1. Live AIs are asked in parallel; if one hasn't answered while
        there is still time to commit, it keeps its last decision instead of missing the epoch."""
        from concurrent.futures import ThreadPoolExecutor, wait

        view = market_view(self.candles, LOOKBACK + cur - self.base + 1, LOOKBACK)
        out, asks = {}, {}
        for name, agent in self.contestants.items():
            live_ai = isinstance(agent, AIRanger) and not agent.offline
            if live_ai and (name not in self.held or self.step % self.args.ai_every == 0):
                asks[name] = agent
            elif live_ai:
                h = self.held[name]
                out[name] = Proposal(h.lower_pct, h.upper_pct, f"held: {h.reason}"[:200], "held")
            else:
                out[name] = agent.propose(view, self.history[name])
        if asks:
            # Leave time to commit before the epoch ends (local chain: time only moves when we say so).
            end = self.chain.hook.functions.epochStart(cur + 1).call()
            # Leave at least half the epoch for the commits, trades and settlement that follow.
            budget = None if self.chain.local else max(5, end - self.chain.now() - self.chain.hook.functions.EPOCH_LENGTH().call() // 2)
            pool = ThreadPoolExecutor(max_workers=len(asks))
            futures = {name: pool.submit(agent.propose, view, self.history[name]) for name, agent in asks.items()}
            wait(futures.values(), timeout=budget)
            for name, fut in futures.items():
                if fut.done() and fut.exception() is None:
                    out[name] = fut.result()
                    self.held[name], self.asked = out[name], self.asked + 1
                else:
                    h = self.held.get(name) or self.contestants[name]._offline(view)
                    out[name] = Proposal(h.lower_pct, h.upper_pct, f"held (model too slow this epoch): {h.reason}"[:200], "held")
            pool.shutdown(wait=False, cancel_futures=True)
        return out

    def commit(self, reg, cur: int, pending, rails: Guardrails) -> None:
        r = reg.functions
        price_rel = tick_to_price(self.chain.tick())
        decisions = self._decide(cur)
        batch = []
        for name, p in decisions.items():
            self.latest[name] = p
            lower, upper = to_ticks(p, price_rel, rails)
            salt = os.urandom(32)
            # Same hash as ContestRegistry.commitmentFor, computed locally (saves a round trip per contestant).
            commitment = Web3.keccak(self.chain.w3.codec.encode(
                ["address", "uint256", "int24", "int24", "bytes32", "bytes32"],
                [ACCOUNTS[name], cur + 1, lower, upper, salt, Web3.keccak(text=p.reason)],
            ))
            batch.append((name, lower, upper, salt, p, commitment))
        results = self.chain.send_many([(r.commit(cur + 1, b[5]), ACCOUNTS[b[0]]) for b in batch])
        for (name, lower, upper, salt, p, commitment), res in zip(batch, results):
            if isinstance(res, Exception):  # e.g. the epoch moved on (slow public chain): skip this commit
                print(f"   {name}: commit for epoch {cur + 1} failed ({str(res)[:60]}); skipped")
                self.write({"type": "missed", "contestant": name, "epoch": cur + 1, "what": "commit"})
                continue
            pending[name][cur + 1] = (lower, upper, salt, p.reason, p)
            self.write({"type": "commit", "contestant": name, "epoch": cur + 1, "commitment": commitment.hex(),
                        "tx": res.transactionHash.hex()})

    def close_days(self, reg) -> None:
        r = reg.functions
        while True:
            try:
                r.closeDay().call({"from": self.chain.market})
            except REVERTS:
                return
            day = r.daysClosed().call() + 1  # read before sending: a public RPC may lag just after a write
            try:
                receipt = self.chain.send(r.closeDay(), self.chain.market)
            except (RuntimeError, *REVERTS):
                return  # a lagging node said the day could close but it can't yet: try again next epoch
            at = receipt.blockNumber
            line = []
            for name in self.contestants:
                d = self.chain.read_at(r.dailyScoreWad(ACCOUNTS[name], day - 1), at) / WAD
                t = self.chain.read_at(r.tStatWad(ACCOUNTS[name]), at) / WAD
                line.append(f"{name}: d={100 * d:+.3f}% t={t:+.2f}")
                self.write({"type": "day", "contestant": name, "day": day, "daily_pct": round(100 * d, 4),
                            "t_stat": round(t, 3)})
            promoted = self.chain.read_at(r.promoted(), at)
            print(f"day {day:>2} closed  " + "  ".join(line) + (f"  PROMOTED {self.name_of(promoted)}"
                                                               if promoted != ZERO else ""))
            if promoted != ZERO:
                self.post_bond(promoted)

    # -- after promotion ----------------------------------------------------------------------------------------

    def post_bond(self, promoted: str) -> None:
        chain = self.chain
        b = chain.bonds.functions
        name = self.name_of(promoted)
        if name is None or b.manager().call().lower() == promoted.lower():
            return
        amount, sigma, aum = b.requiredBond().call()
        # Local chain: the test token is freely mintable, so fund the contestant's bond.
        chain.send(chain.token1.functions.mint(promoted, 2 * amount + 10**18), chain.market)
        chain.send(chain.token1.functions.approve(chain.bonds.address, 2**256 - 1), promoted)
        outgoing = b.manager().call()
        receipt = chain.send(b.postBond(), promoted)
        settled = chain.vault.events.Settled().process_receipt(receipt, errors=DISCARD)
        print(f"   {name} posted a bond of {amount / WAD:.3f} token1 (sigma {sigma / WAD:.4%}/period, "
              f"AUM {aum / WAD:.1f}) and now manages the vault"
              + (f"; outgoing {self.name_of(outgoing)} final-settled" if outgoing != ZERO else ""))
        self.write({"type": "bond", "contestant": name, "amount": amount / WAD, "sigma": sigma / WAD,
                    "aum": aum / WAD, "replaced": self.name_of(outgoing) if outgoing != ZERO else None,
                    "tx": receipt.transactionHash.hex()})
        for ev in settled:
            self.write_settlement(ev, final=True)

    def manage(self, cur: int) -> None:
        """The manager moves the real vault to its current range idea, every `--manage-every` epochs."""
        chain = self.chain
        v = chain.vault.functions
        manager = v.manager().call()
        name = self.name_of(manager) if manager != ZERO else None
        if name is None or name not in self.latest or self.step % self.args.manage_every:
            return
        p = self.latest[name]
        twap = chain.hook.functions.twapTick(self.twap_window).call()
        lower = math.floor((twap + math.log(1 + p.lower_pct / 100) / math.log(1.0001)) / self.spacing) * self.spacing
        upper = math.ceil((twap + math.log(1 + p.upper_pct / 100) / math.log(1.0001)) / self.spacing) * self.spacing
        lower = min(lower, math.floor(twap / self.spacing) * self.spacing)
        upper = max(upper, lower + self.vault_min_width, math.floor(twap / self.spacing) * self.spacing + self.spacing)
        if (lower, upper) == (v.managedLower().call(), v.managedUpper().call()):
            return
        try:
            receipt = chain.send(v.rebalance(lower, upper), manager)
            self.write({"type": "rebalance", "manager": name, "epoch": cur, "lower_tick": lower, "upper_tick": upper,
                        "twap_tick": twap, "reason": p.reason, "tx": receipt.transactionHash.hex()})
        except (RuntimeError, *REVERTS) as e:
            self.write({"type": "rebalance_blocked", "manager": name, "epoch": cur, "lower_tick": lower,
                        "upper_tick": upper, "error": str(e)[:160]})

    def maybe_settle(self) -> None:
        v = self.chain.vault.functions
        if v.manager().call() == ZERO:
            return
        last_time = v.lastSettlement().call()[5]
        if self.chain.now() < last_time + self.period:
            return
        receipt = self.chain.send(v.settle(), self.chain.market)
        for ev in self.chain.vault.events.Settled().process_receipt(receipt, errors=DISCARD):
            self.write_settlement(ev, final=False)
        b = self.chain.bonds.functions
        if b.bond().call() == 0 and b.manager().call() != ZERO:
            gone = self.name_of(b.manager().call())
            receipt = self.chain.send(b.removeExhausted(), self.chain.market)
            print(f"   {gone}'s bond is used up: removed as manager, the vault is passive again")
            self.write({"type": "removed", "manager": gone, "tx": receipt.transactionHash.hex()})

    def write_settlement(self, ev, final: bool) -> None:
        a = ev["args"]
        rec = {
            "type": "settle", "final": final, "manager": self.name_of(a["manager"]),
            "vault_pct": round(100 * a["vaultReturnWad"] / WAD, 4),
            "benchmark_pct": round(100 * a["benchmarkReturnWad"] / WAD, 4),
            "excess": a["excess"] / WAD, "fee": a["fee"] / WAD, "slashed": a["slashed"] / WAD,
            "tx": ev["transactionHash"].hex(),
        }
        self.write(rec)
        what = (f"fee {rec['fee']:.4f}" if rec["fee"] else f"slashed {rec['slashed']:.4f}" if rec["slashed"]
                else "inside the tolerance band")
        print(f"   {'final ' if final else ''}settlement for {rec['manager']}: vault {rec['vault_pct']:+.3f}% vs "
              f"passive {rec['benchmark_pct']:+.3f}% -> {what}")


def main() -> None:
    ap = argparse.ArgumentParser()
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--data", help="CSV of hourly candles")
    src.add_argument("--synthetic", action="store_true", help="random-walk prices")
    src.add_argument("--demo", action="store_true",
                     help="full lifecycle: AI + volatility bot + tight bot, two seasons; calm range-bound market "
                          "in season 1, a much more volatile one from season 2")
    ap.add_argument("--days", type=int, default=None, help="days per season (default: the registry's season length)")
    ap.add_argument("--seasons", type=int, default=None, help="seasons to run (default 1; 2 with --demo)")
    ap.add_argument("--contestants", default=None, help="comma-separated: ai,ai2,volbot,tight")
    ap.add_argument("--ai-model", default=None, help="model for 'ai' (default: OPENROUTER_MODEL or Nemotron)")
    ap.add_argument("--ai2-model", default="baidu/ernie-5.5-flash-preview:free", help="model for the second AI, 'ai2'")
    ap.add_argument("--ai-every", type=int, default=1, help="ask the model every N epochs; hold the range between")
    ap.add_argument("--manage-every", type=int, default=3, help="the manager moves the vault at most every N epochs")
    ap.add_argument("--start-delay", type=int, default=10,
                    help="public chain: epochs of registration before a newly started season begins")
    ap.add_argument("--registration-wait", type=int, default=None,
                    help="seconds of real time to keep registration open before each season (default 0; 90 in --demo)")
    ap.add_argument("--offline", action="store_true", help="never call the model API")
    ap.add_argument("--seed", type=int, default=None,
                    help="market seed for --synthetic/--demo prices (default: a new random one each run, printed so any "
                         "run can be replayed exactly)")
    ap.add_argument("--rpc", default="http://127.0.0.1:8545",
                    help="RPC URL, or several comma-separated (testnet: the runner switches when one rate-limits)")
    ap.add_argument("--deployment", default=None, help="default: deployments/<chain id>.json")
    ap.add_argument("--log", default=os.path.join(ROOT, "agent", "logs", "live.jsonl"))
    args = ap.parse_args()
    load_dotenv(os.path.join(ROOT, ".env"))
    seasons = args.seasons or (2 if args.demo else 1)
    if args.registration_wait is None:
        args.registration_wait = 90 if args.demo else 0
    names = (args.contestants or ("ai,ai2,volbot,tight" if args.demo else "ai,volbot")).split(",")

    if args.deployment is None:
        chain_id = Web3(Web3.HTTPProvider(args.rpc.split(",")[0])).eth.chain_id
        args.deployment = os.path.join(ROOT, "deployments", f"{chain_id}.json")
    with open(args.deployment) as f:
        chain = Chain(args.rpc, json.load(f))
    reg = chain.registry()
    r = reg.functions
    season_epochs = (args.days or r.SEASON_DAYS().call()) * r.EPOCHS_PER_DAY().call()
    # Simulated prices are indexed from the epoch the runner starts at (a resumed testnet season can be far along).
    base = min(chain.epoch(), r.START_EPOCH().call())
    total = LOOKBACK + max(0, r.START_EPOCH().call() - base) + (seasons + 1) * (season_epochs + args.start_delay + 8) + 8
    seed = args.seed if args.seed is not None else int.from_bytes(os.urandom(3), "big")
    if args.data:
        candles = load_candles(args.data)[-total:]
    elif args.demo:
        # Season 1: a calm range-bound market. From season 2 the market turns much more volatile (still
        # range-bound): the strategy that won the calm regime may no longer be the best one.
        split = LOOKBACK + max(0, r.START_EPOCH().call() - base) + season_epochs + 2
        calm = range_candles(split, seed=seed, hourly_vol=0.006)
        candles = calm + range_candles(total - split, seed=seed + 1, hourly_vol=0.018, start=calm[-1].close)
    else:
        candles = synthetic_candles(total, seed=seed)
    if len(candles) < total:
        sys.exit(f"need {total} candles, have {len(candles)}")
    p0 = candles[LOOKBACK - 1].close  # the pool starts at tick 0 = this price

    offline = True if args.offline else None
    pool = {
        # Two AIs on different models, each pinned to its own model so a contestant is always the same AI.
        "ai": AIRanger(offline=offline, name="ai", model=args.ai_model, pinned=True),
        "ai2": AIRanger(offline=offline, name="ai2", model=args.ai2_model, pinned=True),
        "volbot": VolatilityBot(),
        "tight": TightBot(),
    }
    contestants = {n: pool[n] for n in names}
    print(f"price source: {args.data or ('range-bound demo market' if args.demo else 'synthetic random walk')}"
          + ("" if args.data else f", market seed {seed} (replay this exact market with --seed {seed})"))
    for n, a in contestants.items():
        if isinstance(a, AIRanger):
            print(f"{n}: {a.provider}" + (f" ({a.model}), asked every {args.ai_every} epoch(s)" if a.model else " stand-in"))

    os.makedirs(os.path.dirname(args.log), exist_ok=True)
    t0 = time.time()
    with open(args.log, "w") as log:
        runner = Runner(chain, candles, p0, contestants, args, log)
        runner.base = base
        # A deployment whose season already ended (e.g. on a testnet, where time can't be skipped): mark its days and
        # connect a fresh season with a registration window, through BondManager.startSeason.
        r = reg.functions
        if chain.epoch() > r.START_EPOCH().call() + r.SEASON_DAYS().call() * r.EPOCHS_PER_DAY().call():
            runner.close_days(reg)
            nxt = chain.deploy_next_season(reg, chain.epoch() + args.start_delay)
            chain.send(chain.bonds.functions.startSeason(nxt.address), chain.market)
            print(f"the deployed season had ended: started a new season at {nxt.address} "
                  f"(registration open for {args.start_delay} epochs)")
            reg = nxt
        for season in range(1, seasons + 1):
            if season > 1:
                nxt = chain.deploy_next_season(reg, chain.epoch() + (2 if chain.local else args.start_delay))
                chain.send(chain.bonds.functions.startSeason(nxt.address), chain.market)
                reg = nxt
            runner.run_season(reg, season, args.days)

    print(f"\ndone in {time.time() - t0:.0f}s; model calls: {runner.asked}; log: {args.log}")
    m = chain.vault.functions.manager().call()
    print(f"vault manager: {runner.name_of(m) if m != ZERO else 'none (passive)'}")


if __name__ == "__main__":
    main()
