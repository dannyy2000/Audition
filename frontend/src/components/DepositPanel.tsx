import { useCallback, useEffect, useState } from "react";
import { BaseError, ContractFunctionRevertedError, formatUnits, maxUint256, parseUnits, type Address } from "viem";
import abis from "../abis.json";
import { client, deployment } from "../chain";
import type { SeasonState } from "../useSeason";
import { demoWallet, erc20, injectedWallet, IS_LOCAL, write, type Wallet } from "../wallet";

type Balances = { t0: bigint; t1: bigint; shares: bigint; supply: bigint; s0: string; s1: string };

const fmt = (x: bigint, d = 4) => Number(formatUnits(x, 18)).toLocaleString(undefined, { maximumFractionDigits: d });

/** Turn a revert into a sentence a depositor can act on. */
function explain(e: unknown): string {
  if (e instanceof BaseError) {
    const revert = e.walk((err) => err instanceof ContractFunctionRevertedError);
    if (revert instanceof ContractFunctionRevertedError) {
      const name = revert.data?.errorName;
      if (name === "OverCapacity")
        return "The vault is at capacity: the manager's bond covers no more deposits. Withdrawals always work.";
      if (name === "SlippageExceeded") return "The price moved while depositing. Please try again.";
      if (name === "ZeroAmount") return "Enter an amount first.";
      if (name) return `The contract refused: ${name}.`;
    }
    return e.shortMessage;
  }
  return e instanceof Error ? e.message : String(e);
}

export function DepositPanel({ state }: { state: SeasonState }) {
  const [wallet, setWallet] = useState<Wallet | null>(null);
  const [bal, setBal] = useState<Balances | null>(null);
  const [amount, setAmount] = useState("10");
  const [busy, setBusy] = useState<string | null>(null);
  const [msg, setMsg] = useState<{ tone: "ok" | "err"; text: string } | null>(null);
  const d = deployment;

  const refresh = useCallback(async () => {
    if (!d || !wallet) return;
    const [t0, t1, shares, supply, s0, s1] = await Promise.all([
      client.readContract({ address: d.token0, abi: erc20, functionName: "balanceOf", args: [wallet.address] }),
      client.readContract({ address: d.token1, abi: erc20, functionName: "balanceOf", args: [wallet.address] }),
      client.readContract({ address: d.vault, abi: erc20, functionName: "balanceOf", args: [wallet.address] }),
      client.readContract({
        address: d.vault,
        abi: abis.AuditionVault as never,
        functionName: "totalSupply",
      }) as Promise<bigint>,
      client.readContract({ address: d.token0, abi: erc20, functionName: "symbol" }),
      client.readContract({ address: d.token1, abi: erc20, functionName: "symbol" }),
    ]);
    setBal({ t0, t1, shares, supply, s0, s1 });
  }, [d, wallet]);

  useEffect(() => {
    refresh();
    const id = setInterval(refresh, 5000);
    return () => clearInterval(id);
  }, [refresh]);

  const run = async (label: string, fn: () => Promise<string>) => {
    setBusy(label);
    setMsg(null);
    try {
      setMsg({ tone: "ok", text: await fn() });
      await refresh();
    } catch (e) {
      setMsg({ tone: "err", text: explain(e) });
    } finally {
      setBusy(null);
    }
  };

  const connect = (kind: "demo" | "injected") =>
    run("connect", async () => {
      const w = kind === "demo" ? demoWallet() : await injectedWallet();
      setWallet(w);
      return `Connected ${w.address.slice(0, 6)}…${w.address.slice(-4)}`;
    });

  const faucet = () =>
    run("faucet", async () => {
      for (const t of [d!.token0, d!.token1]) await write(wallet!, t, erc20, "mint", [wallet!.address, parseUnits("100", 18)]);
      return "Received 100 of each test token.";
    });

  const ensureAllowance = async (token: Address, need: bigint) => {
    const allowed = await client.readContract({ address: token, abi: erc20, functionName: "allowance", args: [wallet!.address, d!.vault] });
    if (allowed < need) await write(wallet!, token, erc20, "approve", [d!.vault, maxUint256]);
  };

  const deposit = () =>
    run("deposit", async () => {
      const max = parseUnits(amount || "0", 18);
      if (max === 0n) throw new Error("Enter an amount first.");
      await ensureAllowance(d!.token0, max);
      await ensureAllowance(d!.token1, max);
      const hash = await write(wallet!, d!.vault, abis.AuditionVault, "deposit", [max, max, 0n]);
      return `Deposited. The vault took both tokens in its current proportion, at no price input (tx ${hash.slice(0, 10)}…).`;
    });

  const withdraw = (fraction: bigint) =>
    run(`withdraw-${fraction}`, async () => {
      const shares = (bal!.shares * fraction) / 100n;
      if (shares === 0n) throw new Error("You have no shares to withdraw.");
      const hash = await write(wallet!, d!.vault, abis.AuditionVault, "withdraw", [shares, 0n, 0n]);
      return `Withdrew ${fraction}% of your shares, in kind (tx ${hash.slice(0, 10)}…).`;
    });

  const live = state.status === "live" ? state.season : null;
  const nav = live?.vault.nav ?? null;
  const myValue = bal && bal.supply > 0n && nav !== null ? (Number(bal.shares) / Number(bal.supply)) * nav : null;
  const managed = live?.vault.manager != null;

  return (
    <section className="section" id="deposit">
      <div className="container">
        <div className="section__head">
          <span className="eyebrow eyebrow--plain">Deposit</span>
          <h2>Put liquidity behind proven, bonded managers</h2>
          <p className="lead">
            Deposits go into the vault in kind: you add both tokens and get shares. While no agent has proven itself the
            vault stays passive; once one is promoted, its bond insures you against underperformance beyond normal
            noise.
          </p>
        </div>

        <div className="deposit card">
          {!d ? (
            <p className="muted">No deployment found. Deploy first (see the README).</p>
          ) : !wallet ? (
            <div className="deposit__connect">
              <div>
                <h3>Connect to deposit</h3>
                <p className="muted small">
                  {IS_LOCAL
                    ? "Local chain: use the built-in demo account (a public test key, no real funds), or your own wallet."
                    : "Connect a wallet on Unichain Sepolia testnet."}
                </p>
              </div>
              <div className="deposit__buttons">
                {IS_LOCAL && (
                  <button className="btn btn--primary" disabled={!!busy} onClick={() => connect("demo")}>
                    Use demo account
                  </button>
                )}
                <button className={`btn ${IS_LOCAL ? "btn--ghost" : "btn--primary"}`} disabled={!!busy} onClick={() => connect("injected")}>
                  Connect wallet
                </button>
              </div>
            </div>
          ) : (
            <div className="deposit__grid">
              <div className="deposit__col">
                <div className="deposit__who">
                  <span className="pill pill--live">
                    <span className="pulse" /> {wallet.kind === "demo" ? "Demo account" : "Wallet"}
                  </span>
                  <span className="mono small">
                    {wallet.address.slice(0, 6)}…{wallet.address.slice(-4)}
                  </span>
                </div>
                <dl className="kv">
                  <dt>{bal?.s0 ?? "token0"} balance</dt>
                  <dd className="mono">{bal ? fmt(bal.t0) : "…"}</dd>
                  <dt>{bal?.s1 ?? "token1"} balance</dt>
                  <dd className="mono">{bal ? fmt(bal.t1) : "…"}</dd>
                  <dt>Your vault shares</dt>
                  <dd className="mono">{bal ? fmt(bal.shares) : "…"}</dd>
                  <dt>Their value (in {bal?.s1 ?? "token1"})</dt>
                  <dd className="mono">{myValue === null ? "—" : myValue.toLocaleString(undefined, { maximumFractionDigits: 4 })}</dd>
                </dl>
                <button className="btn btn--ghost btn--sm" disabled={!!busy} onClick={faucet}>
                  {busy === "faucet" ? "Minting…" : "Get 100 test tokens of each"}
                </button>
              </div>

              <div className="deposit__col">
                <h3>Deposit</h3>
                <p className="muted small">Up to this much of each token; the vault takes them in its current proportion.</p>
                <div className="field">
                  <input
                    inputMode="decimal"
                    value={amount}
                    onChange={(e) => setAmount(e.target.value.replace(/[^0-9.]/g, ""))}
                    aria-label="Maximum amount of each token"
                  />
                  <span className="field__unit">each</span>
                </div>
                <button className="btn btn--primary" disabled={!!busy} onClick={deposit}>
                  {busy === "deposit" ? "Depositing…" : "Deposit"}
                </button>
                {managed && <p className="small muted">Managed vault: deposits are capped at what the manager's bond covers.</p>}

                <h3 className="deposit__h">Withdraw</h3>
                <p className="muted small">Always available, in kind, your share of everything the vault holds.</p>
                <div className="deposit__buttons">
                  {[25n, 50n, 100n].map((f) => (
                    <button key={String(f)} className="btn btn--ghost btn--sm" disabled={!!busy} onClick={() => withdraw(f)}>
                      {busy === `withdraw-${f}` ? "…" : `${f}%`}
                    </button>
                  ))}
                </div>
              </div>
            </div>
          )}
          {msg && <p className={`notice notice--${msg.tone}`}>{msg.text}</p>}
        </div>
      </div>
    </section>
  );
}
