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

type Eip1193 = {
  request: (args: { method: string; params?: unknown[] }) => Promise<unknown>;
  isMetaMask?: boolean;
  providers?: Eip1193[];
};

/** The browser wallet, preferring MetaMask when several wallet extensions are installed. Uses EIP-6963 (each
 * wallet announces itself by name), because extensions like the Uniswap wallet also claim `window.ethereum`. */
async function browserWallet(): Promise<Eip1193 | undefined> {
  type Announce = { info: { rdns: string; name: string }; provider: Eip1193 };
  const found: Announce[] = [];
  const onAnnounce = (e: Event) => found.push((e as CustomEvent<Announce>).detail);
  window.addEventListener("eip6963:announceProvider", onAnnounce);
  window.dispatchEvent(new Event("eip6963:requestProvider"));
  await new Promise((r) => setTimeout(r, 400));
  window.removeEventListener("eip6963:announceProvider", onAnnounce);
  const metamask = found.find((w) => w.info.rdns === "io.metamask" || /metamask/i.test(w.info.name));
  if (metamask) return metamask.provider;
  const eth = (window as unknown as { ethereum?: Eip1193 }).ethereum;
  return eth?.providers?.find((p) => p.isMetaMask) ?? found[0]?.provider ?? eth;
}

/** Turn wallet errors into something a person can act on. */
function walletError(e: unknown): Error {
  const err = e as { code?: number; message?: string; shortMessage?: string };
  if (err?.code === 4001) return new Error("You rejected the request in MetaMask.");
  if (err?.code === -32002)
    return new Error("MetaMask already has a request waiting: open the MetaMask extension and approve or reject it.");
  return new Error(err?.shortMessage ?? err?.message ?? String(e));
}

export async function injectedWallet(): Promise<Wallet> {
  const eth = await browserWallet();
  if (!eth) throw new Error("No browser wallet found. Install MetaMask in this browser (or use the demo account on a local chain).");
  try {
    const [address] = (await eth.request({ method: "eth_requestAccounts" })) as Address[];
    if (!address) throw new Error("MetaMask returned no account: unlock MetaMask and try again.");
    const chainId = `0x${CHAIN.id.toString(16)}`;
    if ((await eth.request({ method: "eth_chainId" })) !== chainId) {
      try {
        await eth.request({ method: "wallet_switchEthereumChain", params: [{ chainId }] });
      } catch (e) {
        if ((e as { code?: number }).code !== 4902) throw e;
        // The network isn't in MetaMask yet: add it, then switch to it.
        await eth.request({
          method: "wallet_addEthereumChain",
          params: [
            {
              chainId,
              chainName: CHAIN.name,
              nativeCurrency: CHAIN.nativeCurrency,
              rpcUrls: [RPC_URL],
              blockExplorerUrls: CHAIN.blockExplorers ? [CHAIN.blockExplorers.default.url] : undefined,
            },
          ],
        });
        await eth.request({ method: "wallet_switchEthereumChain", params: [{ chainId }] });
      }
    }
    const wallet = createWalletClient({ account: address, chain: CHAIN, transport: custom(eth) });
    return { client: wallet, address, kind: "injected" };
  } catch (e) {
    throw walletError(e);
  }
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
