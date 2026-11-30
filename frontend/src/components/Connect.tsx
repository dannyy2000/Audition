import { useState } from "react";
import { demoWallet, injectedWallet, IS_LOCAL, type Wallet } from "../wallet";

/** Connect buttons: the built-in demo account on a local chain, or a browser wallet. */
export function Connect({ onConnect, note }: { onConnect: (w: Wallet) => void; note?: string }) {
  const [err, setErr] = useState<string | null>(null);
  const go = async (kind: "demo" | "injected") => {
    setErr(null);
    try {
      onConnect(kind === "demo" ? demoWallet() : await injectedWallet());
    } catch (e) {
      setErr(e instanceof Error ? e.message : String(e));
    }
  };
  return (
    <div className="deposit__connect">
      <div>
        <h3>Connect a wallet</h3>
        <p className="muted small">
          {note ??
            (IS_LOCAL
              ? "Local chain: use the built-in demo account (a public test key, no real funds), or your own wallet."
              : "Connect a wallet on Unichain Sepolia testnet.")}
        </p>
        {err && <p className="notice notice--err">{err}</p>}
      </div>
      <div className="deposit__buttons">
        {IS_LOCAL && (
          <button className="btn btn--primary" onClick={() => go("demo")}>
            Use demo account
          </button>
        )}
        <button className={`btn ${IS_LOCAL ? "btn--ghost" : "btn--primary"}`} onClick={() => go("injected")}>
          Connect wallet
        </button>
      </div>
    </div>
  );
}
