import { createPublicClient, fallback, http, type Address, type PublicClient } from "viem";
import { foundry, unichainSepolia } from "viem/chains";
import abis from "./abis.json";

// Addresses come from ../deployments/<chainId>.json, written by script/Deploy.s.sol.
const deployments = import.meta.glob("../../deployments/*.json", { eager: true, import: "default" }) as Record<
  string,
  Deployment
>;

export type Deployment = {
  chainId: number;
  epochLength: number;
  poolManager: Address;
  token0: Address;
  token1: Address;
  hook: Address;
  vault: Address;
  registry: Address;
  bondManager: Address;
  deployBlock?: number;
};

const CHAIN_ID = Number(import.meta.env.VITE_CHAIN_ID ?? 31337);
/** How often the page refreshes from the chain: fast on a local chain, gently on a public RPC. */
export const POLL_MS = CHAIN_ID === 31337 ? 4000 : 15000;
// One RPC URL, or several comma-separated: the site falls back to the next when one fails or rate-limits.
const RPC_URLS = ((import.meta.env.VITE_RPC_URL as string | undefined) ?? "http://127.0.0.1:8545")
  .split(",")
  .map((u) => u.trim())
  .filter(Boolean);
export const RPC_URL = RPC_URLS[0];

export const deployment: Deployment | undefined = Object.entries(deployments).find(([path]) =>
  path.endsWith(`/${CHAIN_ID}.json`),
)?.[1];

export const client: PublicClient = createPublicClient({
  chain: CHAIN_ID === unichainSepolia.id ? unichainSepolia : { ...foundry, id: CHAIN_ID },
  // Public RPCs can be slow under load: wait longer and retry quietly before a refresh counts as failed.
  transport:
    CHAIN_ID === 31337
      ? http(RPC_URL)
      : fallback(RPC_URLS.map((u) => http(u, { timeout: 30_000, retryCount: 2, retryDelay: 1_500 }))),
  // Bundle the many reads of one refresh into a few multicalls: public RPCs rate-limit busy pages.
  batch: CHAIN_ID === 31337 ? undefined : { multicall: true },
}) as PublicClient;

// Known contestants. The registry stores addresses only; names are display labels.
// The second AI's model is chosen per run (agent/live.py --ai2-model); its display name is a build setting.
const AI2_NAME = (import.meta.env.VITE_AI2_NAME as string | undefined) ?? "AI · ERNIE";

export type Kind = "ai" | "ai2" | "bot" | "tight" | "guest" | "other";
export const LABELS: Record<string, { name: string; kind: Kind }> = {
  "0x70997970c51812dc3a010c7d01b50e0d17dc79c8": { name: "AI · Nemotron", kind: "ai" },
  "0x9965507d1a55bcc2695c58ba16fb37d819b0a4dc": { name: AI2_NAME, kind: "ai2" },
  "0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc": { name: "Volatility bot", kind: "bot" },
  "0x90f79bf6eb2c4f870365e785982e1f101e93b906": { name: "Tight bot", kind: "tight" },
  "0x15d34aaf54267db7d7c367839aaf71a00a2c6a65": { name: "Your agent", kind: "guest" },
  // Testnet contestant wallets (agent/live.py on Unichain Sepolia).
  "0xa4b4a60fa76a1d25bce442e2c5bdc542305face7": { name: "AI · Nemotron", kind: "ai" },
  "0x8ff40e31dff6a909230a6b308e2505e60cc83ba6": { name: AI2_NAME, kind: "ai2" },
  "0x51a76f12da29b24f984697b6676922a88d78150f": { name: "Volatility bot", kind: "bot" },
  "0xa08cce857237f228c8a5650327da57cefa911ee0": { name: "Tight bot", kind: "tight" },
  // Testnet: the builder's wallet plays as "your agent" when registered from the website.
  "0x58a8d815ee6d1ddd027341650139b21c3258172b": { name: "Your agent", kind: "guest" },
};
export const isAI = (k: Kind) => k === "ai" || k === "ai2";

export const nameOf = (a: string | null | undefined) =>
  a ? (LABELS[a.toLowerCase()]?.name ?? `${a.slice(0, 6)}…${a.slice(-4)}`) : "—";

const WAD = 1e18;
const num = (x: unknown) => Number(x as bigint) / WAD;

export type Contestant = {
  address: Address;
  name: string;
  kind: Kind;
  days: number;
  meanPct: number;
  tStat: number;
  daily: number[]; // daily paired scores, percent
};

export type Reveal = {
  contestant: Address;
  epoch: number;
  lower: number;
  upper: number;
  startTick: number | null;
  returnPct: number;
  incumbentPct: number | null;
  reason: string;
  tx: string;
};

export type LifecycleEvent =
  | { type: "season"; season: number; registry: Address; block: bigint; tx: string }
  | { type: "promoted"; who: Address; day: number; tStat: number; season: number; block: bigint; tx: string }
  | { type: "bond"; who: Address; amount: number; sigma: number; aum: number; block: bigint; tx: string }
  | { type: "rebalance"; who: Address; lower: number; upper: number; twap: number; block: bigint; tx: string }
  | { type: "removed"; who: Address; block: bigint; tx: string }
  | {
      type: "settle";
      who: Address;
      vaultPct: number;
      benchmarkPct: number;
      excess: number;
      fee: number;
      slashed: number;
      block: bigint;
      tx: string;
    };

export type Season = {
  season: number;
  epoch: number;
  startEpoch: number;
  epochsPerDay: number;
  seasonDays: number;
  daysClosed: number;
  checkpoints: { day: number; bar: number }[];
  promoted: Address | null;
  promotedOnDay: number;
  contestants: Contestant[];
  reveals: Reveal[];
  vault: {
    manager: Address | null;
    shares: number;
    nav: number | null;
    bond: number;
    capacity: number | null;
    range: [number, number] | null;
  };
  lifecycle: LifecycleEvent[];
};

const ZERO = "0x0000000000000000000000000000000000000000";

function read(address: Address, abi: unknown, functionName: string, args: unknown[] = []) {
  return client.readContract({ address, abi: abi as never, functionName, args } as never) as Promise<unknown>;
}

export function tSeries(daily: number[]): number[] {
  // Running paired t-statistic after each day, as the registry computes it (0 before day 2).
  const out: number[] = [];
  let s1 = 0;
  let s2 = 0;
  daily.forEach((d, i) => {
    s1 += d;
    s2 += d * d;
    const n = i + 1;
    const spread = n * s2 - s1 * s1;
    out.push(n < 2 || spread <= 0 ? 0 : (s1 * Math.sqrt(n - 1)) / Math.sqrt(spread));
  });
  return out;
}

export async function loadSeason(d: Deployment): Promise<Season> {
  const R = abis.ContestRegistry;
  // The current season's registry: the bond manager moves to the next one when a new season starts.
  const reg = (await read(d.bondManager, abis.BondManager, "registry")) as Address;
  const [epoch, startEpoch, epochsPerDay, seasonDays, daysClosed, promoted, promotedOnDay, count] = await Promise.all([
    read(d.hook, abis.AuditionHook, "currentEpoch"),
    read(reg, R, "START_EPOCH"),
    read(reg, R, "EPOCHS_PER_DAY"),
    read(reg, R, "SEASON_DAYS"),
    read(reg, R, "daysClosed"),
    read(reg, R, "promoted"),
    read(reg, R, "promotedOnDay"),
    read(reg, R, "contestantCount"),
  ]);

  const checkpoints: { day: number; bar: number }[] = [];
  for (let i = 0; i < 16; i++) {
    try {
      const [day, bar] = await Promise.all([read(reg, R, "checkpointDays", [BigInt(i)]), read(reg, R, "barsWad", [BigInt(i)])]);
      checkpoints.push({ day: Number(day), bar: num(bar) });
    } catch {
      break;
    }
  }

  const closed = Number(daysClosed);
  const addresses = (await Promise.all(
    Array.from({ length: Number(count) }, (_, i) => read(reg, R, "contestants", [BigInt(i)])),
  )) as Address[];
  const contestants: Contestant[] = await Promise.all(
    addresses.map(async (a) => {
      const [stats, t, ...daily] = await Promise.all([
        read(reg, R, "stats", [a]) as Promise<[bigint, bigint, bigint]>,
        read(reg, R, "tStatWad", [a]),
        ...Array.from({ length: closed }, (_, day) => read(reg, R, "dailyScoreWad", [a, BigInt(day)])),
      ]);
      const label = LABELS[a.toLowerCase()];
      const days = Number(stats[0]);
      return {
        address: a,
        name: label?.name ?? `${a.slice(0, 6)}…${a.slice(-4)}`,
        kind: label?.kind ?? "other",
        days,
        meanPct: days ? (100 * num(stats[1])) / days : 0,
        tStat: Math.max(-1e6, Math.min(1e6, num(t))),
        daily: daily.map((x) => 100 * num(x)),
      };
    }),
  );

  const reveals = await loadReveals(d, reg);
  const lifecycle = await loadLifecycle(d);

  const [manager, shares, bond, capacity, lo, hi] = await Promise.all([
    read(d.vault, abis.AuditionVault, "manager"),
    read(d.vault, abis.AuditionVault, "totalSupply"),
    read(d.bondManager, abis.BondManager, "bond"),
    read(d.bondManager, abis.BondManager, "capacity"),
    read(d.vault, abis.AuditionVault, "managedLower"),
    read(d.vault, abis.AuditionVault, "managedUpper"),
  ]);
  const managed = manager !== ZERO;
  let nav: number | null = null;
  try {
    const twap = await read(d.hook, abis.AuditionHook, "twapTick", [1800]);
    nav = num(await read(d.vault, abis.AuditionVault, "navAt", [twap]));
  } catch {
    nav = null; // not enough oracle history yet
  }

  return {
    season: lifecycle.filter((e) => e.type === "season").length + 1,
    epoch: Number(epoch),
    startEpoch: Number(startEpoch),
    epochsPerDay: Number(epochsPerDay),
    seasonDays: Number(seasonDays),
    daysClosed: closed,
    checkpoints,
    promoted: promoted === ZERO ? null : (promoted as Address),
    promotedOnDay: Number(promotedOnDay),
    contestants,
    reveals,
    vault: {
      manager: managed ? (manager as Address) : null,
      shares: num(shares),
      nav,
      bond: num(bond),
      capacity: managed ? num(capacity) : null,
      range: managed && Number(hi) > Number(lo) ? [Number(lo), Number(hi)] : null,
    },
    lifecycle,
  };
}

type Log = { args: Record<string, unknown>; transactionHash: string; blockNumber: bigint; logIndex: number };

/** Event search that public RPCs accept: in chunks of at most 900 blocks, always with an address, and incremental
 * (each refresh only scans blocks it hasn't seen). A local chain gets one plain query. */
const CHUNK = 900n;
const scanned = new Map<string, { to: bigint; logs: Log[] }>();
async function getEvents(address: Address | Address[], abi: unknown, eventName: string): Promise<Log[]> {
  const from = BigInt(deployment?.deployBlock ?? 0);
  if (CHAIN_ID === 31337) {
    return client.getContractEvents({ address, abi: abi as never, eventName, fromBlock: from } as never) as Promise<Log[]>;
  }
  const key = `${[address].flat().join(",")}:${eventName}`;
  const cached = scanned.get(key) ?? { to: from - 1n, logs: [] };
  const latest = await client.getBlockNumber();
  for (let start = cached.to + 1n; start <= latest; start += CHUNK) {
    const end = start + CHUNK - 1n > latest ? latest : start + CHUNK - 1n;
    const logs = (await client.getContractEvents({
      address,
      abi: abi as never,
      eventName,
      fromBlock: start,
      toBlock: end,
    } as never)) as Log[];
    cached.logs.push(...logs);
    cached.to = end;
  }
  scanned.set(key, cached);
  return cached.logs;
}

/** Promotions, bonds, vault moves, settlements and new seasons, in on-chain order. */
async function loadLifecycle(d: Deployment): Promise<LifecycleEvent[]> {
  const ev = getEvents;
  const seasons = await ev(d.bondManager, abis.BondManager, "SeasonStarted");
  const allRegistries = [d.registry, ...seasons.map((e) => e.args.registry as Address)];
  const [promoted, bonds, rebalances, settles, removed] = await Promise.all([
    ev(allRegistries, abis.ContestRegistry, "Promoted"),
    ev(d.bondManager, abis.BondManager, "BondPosted"),
    ev(d.vault, abis.AuditionVault, "Rebalanced"),
    ev(d.vault, abis.AuditionVault, "Settled"),
    ev(d.bondManager, abis.BondManager, "ManagerRemoved"),
  ]);
  const registries = [d.registry.toLowerCase(), ...seasons.map((e) => String(e.args.registry).toLowerCase())];
  const seasonOf = (addr: string) => registries.indexOf(addr.toLowerCase()) + 1;
  const tagged: (LifecycleEvent & { i: number })[] = [
    ...seasons.map((e, k) => ({
      type: "season" as const,
      season: k + 2,
      registry: e.args.registry as Address,
      block: e.blockNumber,
      tx: e.transactionHash,
      i: e.logIndex,
    })),
    ...promoted
      .filter((e) => seasonOf((e as unknown as { address: string }).address) > 0)
      .map((e) => ({
        type: "promoted" as const,
        who: e.args.contestant as Address,
        day: Number(e.args.day),
        tStat: num(e.args.tStatWad),
        season: seasonOf((e as unknown as { address: string }).address),
        block: e.blockNumber,
        tx: e.transactionHash,
        i: e.logIndex,
      })),
    ...bonds.map((e) => ({
      type: "bond" as const,
      who: e.args.manager as Address,
      amount: num(e.args.amount),
      sigma: num(e.args.sigmaWad),
      aum: num(e.args.aum),
      block: e.blockNumber,
      tx: e.transactionHash,
      i: e.logIndex,
    })),
    ...rebalances.map((e) => ({
      type: "rebalance" as const,
      who: e.args.manager as Address,
      lower: Number(e.args.tickLower),
      upper: Number(e.args.tickUpper),
      twap: Number(e.args.twapTick),
      block: e.blockNumber,
      tx: e.transactionHash,
      i: e.logIndex,
    })),
    ...settles.map((e) => ({
      type: "settle" as const,
      who: e.args.manager as Address,
      vaultPct: 100 * num(e.args.vaultReturnWad),
      benchmarkPct: 100 * num(e.args.benchmarkReturnWad),
      excess: num(e.args.excess),
      fee: num(e.args.fee),
      slashed: num(e.args.slashed),
      block: e.blockNumber,
      tx: e.transactionHash,
      i: e.logIndex,
    })),
    ...removed.map((e) => ({
      type: "removed" as const,
      who: e.args.manager as Address,
      block: e.blockNumber,
      tx: e.transactionHash,
      i: e.logIndex,
    })),
  ];
  tagged.sort((a, b) => (a.block === b.block ? a.i - b.i : a.block < b.block ? -1 : 1));
  return tagged.map(({ i: _i, ...e }) => e as LifecycleEvent);
}

async function loadReveals(d: Deployment, reg: Address): Promise<Reveal[]> {
  const abi = abis.ContestRegistry as never;
  const [revealed, scored] = await Promise.all([
    getEvents(reg, abi, "Revealed"),
    getEvents(reg, abi, "EpochScored"),
  ]);
  const incumbent = new Map<number, number>();
  for (const e of scored as unknown as { args: { epoch: bigint; incumbentReturnWad: bigint } }[]) {
    incumbent.set(Number(e.args.epoch), 100 * num(e.args.incumbentReturnWad));
  }
  const recent = (revealed as { args: Record<string, unknown>; transactionHash: string }[]).slice(-60);
  return Promise.all(
    recent.map(async (e) => {
      const epoch = Number(e.args.epoch as bigint);
      let startTick: number | null = null;
      try {
        startTick = Number(await read(d.hook, abis.AuditionHook, "boundaryTick", [BigInt(epoch)]));
      } catch {
        startTick = null;
      }
      return {
        contestant: e.args.contestant as Address,
        epoch,
        lower: Number(e.args.tickLower),
        upper: Number(e.args.tickUpper),
        startTick,
        returnPct: 100 * num(e.args.returnWad),
        incumbentPct: incumbent.get(epoch) ?? null,
        reason: e.args.reason as string,
        tx: e.transactionHash,
      };
    }),
  );
}
