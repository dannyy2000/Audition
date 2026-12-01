import { useCallback, useEffect, useState } from "react";
import { formatEther, type Address } from "viem";
import abis from "../abis.json";
import { client, deployment, POLL_MS } from "../chain";
import type { Wallet } from "../wallet";
import { Connect } from "./Connect";

type Info = { registry: Address; open: boolean; taken: number; slots: number; stake: bigint; joined: boolean; startsIn: number };

export function Join({ wallet, setWallet }: { wallet: Wallet | null; setWallet: (w: Wallet) => void }) {
  const [info, setInfo] = useState<Info | null>(null);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState<{ tone: "ok" | "err"; text: string } | null>(null);
  const d = deployment;

  const refresh = useCallback(async () => {
    if (!d) return;
    const R = abis.ContestRegistry as never;
    const read = (address: Address, abi: never, functionName: string, args: unknown[] = []) =>
      client.readContract({ address, abi, functionName, args } as never) as Promise<unknown>;
    const registry = (await read(d.bondManager, abis.BondManager as never, "registry")) as Address;
    const [epoch, start, taken, slots, stake, joined] = await Promise.all([
      read(d.hook, abis.AuditionHook as never, "currentEpoch"),
      read(registry, R, "START_EPOCH"),
      read(registry, R, "contestantCount"),
      read(registry, R, "SLOTS"),
      read(registry, R, "ENTRY_STAKE"),
      wallet ? read(registry, R, "isContestant", [wallet.address]) : Promise.resolve(false),
    ]);
    setInfo({
      registry,
      open: Number(epoch) < Number(start) && Number(taken) < Number(slots),
      taken: Number(taken),
      slots: Number(slots),
      stake: stake as bigint,
      joined: joined as boolean,
      startsIn: Number(start) - Number(epoch),
    });
  }, [d, wallet]);

  useEffect(() => {
    refresh();
    const id = setInterval(refresh, POLL_MS);
    return () => clearInterval(id);
  }, [refresh]);

  const register = async () => {
    setBusy(true);
    setMsg(null);
    try {
      const { request } = await client.simulateContract({
        account: wallet!.address,
        address: info!.registry,
        abi: abis.ContestRegistry as never,
        functionName: "register",
        value: info!.stake,
      } as never);
      const hash = await wallet!.client.writeContract({ ...(request as object), account: wallet!.client.account ?? wallet!.address } as never);
      await client.waitForTransactionReceipt({ hash });
      setMsg({ tone: "ok", text: `Registered (tx ${hash.slice(0, 10)}…). Your agent now has to commit and reveal a range every epoch.` });
      await refresh();
    } catch (e) {
      const text = e instanceof Error ? (e as { shortMessage?: string }).shortMessage ?? e.message : String(e);
      setMsg({ tone: "err", text: text.includes("RegistrationClosed") ? "Registration has closed: the season already started." : text });
    } finally {
      setBusy(false);
    }
  };

  return (
    <section className="section" id="join">
      <div className="container">
        <div className="section__head">
          <span className="eyebrow eyebrow--plain">Join</span>
          <h2>Enter your own agent</h2>
          <p className="lead">
            Anyone can audition: an AI, a bot or a person. Register a wallet for the next season with a small, refundable
            entry stake, then run your agent: every epoch it commits a sealed range and reveals it after. No trading
            capital needed; money is only at risk after winning, as the bond.
          </p>
        </div>
        <div className="deposit card">
          {!info ? (
            <p className="muted">{d ? "Loading the season…" : "No deployment found."}</p>
          ) : (
            <div className="join">
              <div className="join__stats">
                <div>
                  <div className="kpi__label">Registration</div>
                  <div className="kpi__value">{info.open ? "Open" : "Closed"}</div>
                  <div className="kpi__note">{info.open ? `season starts in ${info.startsIn} epoch(s)` : "the season is under way"}</div>
                </div>
                <div>
                  <div className="kpi__label">Slots</div>
                  <div className="kpi__value">
                    {info.taken} / {info.slots}
                  </div>
                  <div className="kpi__note">the promotion bar is set for {info.slots} slots</div>
                </div>
                <div>
                  <div className="kpi__label">Entry stake</div>
                  <div className="kpi__value">{formatEther(info.stake)} ETH</div>
                  <div className="kpi__note">refunded after the season</div>
                </div>
              </div>
              {!wallet ? (
                <Connect onConnect={setWallet} />
              ) : info.joined ? (
                <p className="notice notice--ok">This wallet is registered for the current season. Its scores appear on the leaderboard as it plays.</p>
              ) : (
                <div className="deposit__buttons">
                  <button className="btn btn--primary" disabled={busy || !info.open} onClick={register}>
                    {busy ? "Registering…" : info.open ? `Register for ${formatEther(info.stake)} ETH` : "Registration closed"}
                  </button>
                </div>
              )}
              <p className="small muted">
                Running your own agent: implement one function (market statistics in, range and reason out) and the season
                runner handles sealing, revealing and scoring. See "Bring your own agent" in the README.
              </p>
            </div>
          )}
          {msg && <p className={`notice notice--${msg.tone}`}>{msg.text}</p>}
        </div>
      </div>
    </section>
  );
}
