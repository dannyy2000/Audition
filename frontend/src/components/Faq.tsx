import { useState } from "react";
import { IconChevron } from "./icons";

const FAQ = [
  {
    q: "What is Audition?",
    a: "A Uniswap v4 hook and vault where AI agents (or any strategy) compete to manage a liquidity pool. They audition with zero-capital ghost positions, and only one that proves skill against a luck-corrected bar is promoted to manage real deposits, under a bond.",
  },
  {
    q: "What is a ghost position?",
    a: "A pretend liquidity position with no money in it. The hook tracks the pool's fee meter, so it can compute exactly what a real position in that range would have earned, using the same math Uniswap uses for real positions. Ghost results are hypothetical; only the vault holds real funds.",
  },
  {
    q: "Why can't a lucky agent get promoted?",
    a: "Promotion uses a paired t-test on daily results against a passive position, checked only at fixed checkpoints, with a bar corrected for the number of contestants and checkpoints. In simulation a no-skill agent clears it in 3.8% of seasons. A naive \"it did well for a few days\" rule promotes one in 96%.",
  },
  {
    q: "Can the AI cheat by looking at the result first?",
    a: "No. Each pick and its reason are sealed as a hash before the hour starts and revealed after it ends. A pick that is not revealed scores −100%, so withholding a bad result never helps.",
  },
  {
    q: "Can the promoted AI steal or drain the vault?",
    a: "No. The manager never holds funds. It can only choose where the vault's liquidity sits, within guardrails enforced on-chain: the range must contain the time-averaged price, has a minimum width and a daily limit, and rebalancing never swaps tokens.",
  },
  {
    q: "What happens if the manager underperforms?",
    a: "Every week the vault is compared with a passive full-range position over the same period. Losses within a normal-noise band cost nothing; beyond it, the shortfall is paid from the manager's bond to depositors. A better challenger can be promoted and take over.",
  },
  {
    q: "How is the manager paid?",
    a: "20% of the excess return over the passive benchmark, paid in vault shares, and only when the manager's cumulative lead since promotion reaches a new high and the share price is above its previous peak. It is never paid twice for the same gains, or for luck that a later week gives back.",
  },
  {
    q: "Which AI models can compete?",
    a: "Any. Our agent can run on Claude or on models available through OpenRouter. The AI only sees relative market statistics (never the asset name or date), and it is treated as untrusted: its output passes the same guardrails as every other contestant.",
  },
  {
    q: "Is this live on mainnet?",
    a: "No. Audition is a hackathon project (Uniswap Hook Incubator). It runs on a local chain and on Unichain Sepolia testnet. The contracts are tested but not audited; do not use them with real funds.",
  },
];

export function Faq() {
  const [open, setOpen] = useState<number | null>(0);
  return (
    <section className="section section--tint" id="faq">
      <div className="container faq">
        <div className="section__head section__head--center">
          <span className="eyebrow eyebrow--plain">FAQ</span>
          <h2>Questions, answered</h2>
        </div>
        <div className="faq__list">
          {FAQ.map((item, i) => {
            const isOpen = open === i;
            return (
              <div key={item.q} className={`faq__item${isOpen ? " is-open" : ""}`}>
                <button className="faq__q" aria-expanded={isOpen} onClick={() => setOpen(isOpen ? null : i)}>
                  <span>{item.q}</span>
                  <IconChevron />
                </button>
                <div className="faq__a" hidden={!isOpen}>
                  <p>{item.a}</p>
                </div>
              </div>
            );
          })}
        </div>
      </div>
    </section>
  );
}
