import {
  createWalletClient,
  custom,
  http,
  parseAbi,
  type Address,
  type Chain,
  type WalletClient,
} from "viem";
import { privateKeyToAccount } from "viem/accounts";
import { foundry, unichainSepolia } from "viem/chains";
import { client, deployment } from "./chain";

export const CHAIN_ID = Number(import.meta.env.VITE_CHAIN_ID ?? 31337);
const RPC_URL = (import.meta.env.VITE_RPC_URL as string | undefined) ?? "http://127.0.0.1:8545";
export const IS_LOCAL = CHAIN_ID === 31337;
export const CHAIN: Chain = CHAIN_ID === unichainSepolia.id ? unichainSepolia : { ...foundry, id: CHAIN_ID };

// Anvil's public test account #4: only usable on a local chain, never holds real funds.
const DEMO_KEY = "0x47e179ec197488593b187f80a00eb0da91f1b9d0b13f8733639f19c30a34926a";

export const erc20 = parseAbi([
  "function balanceOf(address) view returns (uint256)",
  "function allowance(address,address) view returns (uint256)",
  "function approve(address,uint256) returns (bool)",
  "function mint(address,uint256)",
  "function symbol() view returns (string)",
]);

export type Wallet = { client: WalletClient; address: Address; kind: "demo" | "injected" };

export function demoWallet(): Wallet {
  const account = privateKeyToAccount(DEMO_KEY);
  return { client: createWalletClient({ account, chain: CHAIN, transport: http(RPC_URL) }), address: account.address, kind: "demo" };
}

type Eip1193 = { request: (args: { method: string; params?: unknown[] }) => Promise<unknown> };

export async function injectedWallet(): Promise<Wallet> {
  const eth = (window as unknown as { ethereum?: Eip1193 }).ethereum;
  if (!eth) throw new Error("No browser wallet found. Install MetaMask (or use the demo account on a local chain).");
  const wallet = createWalletClient({ chain: CHAIN, transport: custom(eth) });
  const [address] = await wallet.requestAddresses();
  try {
    await wallet.switchChain({ id: CHAIN.id });
  } catch {
    await wallet.addChain({ chain: CHAIN });
  }
  return { client: wallet, address, kind: "injected" };
}

/** Send a contract write and wait until it is mined. Returns the transaction hash. */
export async function write(
  w: Wallet,
  address: Address,
  abi: unknown,
  functionName: string,
  args: unknown[],
): Promise<`0x${string}`> {
  const { request } = await client.simulateContract({
    account: w.address,
    address,
    abi: abi as never,
    functionName,
    args,
  } as never);
  const hash = await w.client.writeContract({ ...(request as object), account: w.client.account ?? w.address } as never);
  const receipt = await client.waitForTransactionReceipt({ hash });
  if (receipt.status !== "success") throw new Error("Transaction failed");
  return hash;
}

export const tokens = () => (deployment ? { token0: deployment.token0, token1: deployment.token1 } : null);
