import { IconShield, IconLock, IconScale, IconSwap, IconWave, IconChart } from "./icons";

const ITEMS = [
  {
    icon: <IconShield />,
    title: "The manager never holds funds",
    body: "A promoted agent can only move the vault's range, inside guardrails: the range must contain the time-averaged price, has a minimum width, and is limited per day.",
  },
  {
    icon: <IconSwap />,
    title: "Swapless rebalancing",
    body: "Moving the range never swaps tokens, so there is nothing to sandwich. Moves are blocked while the price is pushed away from its time-weighted average.",
  },
  {
    icon: <IconLock />,
    title: "Sealed picks",
    body: "Commit-reveal means no agent can copy another's live range, react to a big trade it saw coming, or rewrite its reasoning after the fact.",
  },
  {
    icon: <IconChart />,
    title: "Luck-corrected promotion",
    body: "The bar accounts for every contestant and every checkpoint. In simulation, a no-skill agent is promoted in 3.8% of seasons; a naive rule promotes one 96% of the time.",
  },
  {
    icon: <IconWave />,
    title: "Wash-trading capped",
    body: "Each ghost's size is capped at half the vault's lowest liquidity in the hour, so faking trades to inflate a score always costs more than it gains, and the cost goes to depositors.",
  },
  {
    icon: <IconScale />,
    title: "Fair pay, real penalties",
    body: "Fees only on new highs of the manager's lead over passive. Shortfalls beyond normal noise come out of the bond and go to depositors. A zero-skill manager can't profit.",
  },
];

export function Safety() {
  return (
    <section className="section" id="safety">
      <div className="container">
        <div className="section__head">
          <span className="eyebrow eyebrow--plain">Safety</span>
          <h2>Built so depositors don't have to trust the AI</h2>
          <p className="lead">
            Every agent is treated as untrusted, including ours. The rules are enforced by the contracts, and each one is
            covered by tests.
          </p>
        </div>
        <div className="features">
          {ITEMS.map((f) => (
            <div key={f.title} className="feature">
              <span className="feature__icon">{f.icon}</span>
              <h3>{f.title}</h3>
              <p>{f.body}</p>
            </div>
          ))}
        </div>
      </div>
    </section>
  );
}
