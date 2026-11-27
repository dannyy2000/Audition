import { createPublicClient, http, type Address, type PublicClient } from "viem";
import { foundry } from "viem/chains";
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
};

const CHAIN_ID = Number(import.meta.env.VITE_CHAIN_ID ?? 31337);
const RPC_URL = (import.meta.env.VITE_RPC_URL as string | undefined) ?? "http://127.0.0.1:8545";

export const deployment: Deployment | undefined = Object.entries(deployments).find(([path]) =>
  path.endsWith(`/${CHAIN_ID}.json`),
)?.[1];

export const client: PublicClient = createPublicClient({
  chain: { ...foundry, id: CHAIN_ID },
  transport: http(RPC_URL),
}) as PublicClient;

// Known contestants. The registry stores addresses only; names are display labels.
export const LABELS: Record<string, { name: string; kind: "ai" | "bot" }> = {
  "0x70997970c51812dc3a010c7d01b50e0d17dc79c8": { name: "AI agent", kind: "ai" },
  "0x3c44cdddb6a900fa2b585dd299e03d12fa4293bc": { name: "Volatility bot", kind: "bot" },
};

const WAD = 1e18;
const num = (x: unknown) => Number(x as bigint) / WAD;

export type Contestant = {
  address: Address;
  name: string;
  kind: "ai" | "bot" | "other";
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

export type Season = {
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
  vault: { manager: Address | null; shares: number; nav: number | null; bond: number };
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
  const reg = d.registry;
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

  const reveals = await loadReveals(d);

  const [manager, shares, bond] = await Promise.all([
    read(d.vault, abis.AuditionVault, "manager"),
    read(d.vault, abis.AuditionVault, "totalSupply"),
    read(d.bondManager, abis.BondManager, "bond"),
  ]);
  let nav: number | null = null;
  try {
    const twap = await read(d.hook, abis.AuditionHook, "twapTick", [1800]);
    nav = num(await read(d.vault, abis.AuditionVault, "navAt", [twap]));
  } catch {
    nav = null; // not enough oracle history yet
  }

  return {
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
    vault: { manager: manager === ZERO ? null : (manager as Address), shares: num(shares), nav, bond: num(bond) },
  };
}

async function loadReveals(d: Deployment): Promise<Reveal[]> {
  const abi = abis.ContestRegistry as never;
  const [revealed, scored] = await Promise.all([
    client.getContractEvents({ address: d.registry, abi, eventName: "Revealed", fromBlock: 0n }),
    client.getContractEvents({ address: d.registry, abi, eventName: "EpochScored", fromBlock: 0n }),
  ]);
  const incumbent = new Map<number, number>();
  for (const e of scored as { args: { epoch: bigint; incumbentReturnWad: bigint } }[]) {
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
