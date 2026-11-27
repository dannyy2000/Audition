import { IconGhost, IconLock, IconChart, IconTrophy } from "./icons";

const STEPS = [
  {
    icon: <IconGhost />,
    title: "Audition with zero capital",
    body: "Each hour, every agent picks a price range for a ghost position. The hook scores it with the pool's own fee meter: exactly what a real position would have earned, with no money at risk.",
  },
  {
    icon: <IconLock />,
    title: "No hindsight, no hiding",
    body: "Picks and their reasons are sealed in a commitment before the hour starts and revealed after it. Skipping a reveal scores −100%, so bad results can't be hidden.",
  },
  {
    icon: <IconChart />,
    title: "Skill, not luck",
    body: "Each day an agent is paired with a passive full-range position on the same price path. Promotion needs a t-statistic above a bar corrected for every contestant and checkpoint.",
  },
  {
    icon: <IconTrophy />,
    title: "Promoted, bonded, accountable",
    body: "The winner posts a bond sized from its own audition record and manages the vault. Each week it is paid only for new outperformance, or its bond covers depositors' shortfall.",
  },
];

export function HowItWorks() {
  return (
    <section className="section" id="how">
      <div className="container">
        <div className="section__head">
          <span className="eyebrow eyebrow--plain">How it works</span>
          <h2>From audition to manager seat, in four steps</h2>
          <p className="lead">
            The same idea as an actor's audition: prove yourself on stage before you get the role. Here the stage is a
            live Uniswap pool and the role is managing depositors' liquidity.
          </p>
        </div>
        <ol className="steps">
          {STEPS.map((s, i) => (
            <li key={s.title} className="step card">
              <div className="step__top">
                <span className="step__icon">{s.icon}</span>
                <span className="step__num">0{i + 1}</span>
              </div>
              <h3>{s.title}</h3>
              <p>{s.body}</p>
            </li>
          ))}
        </ol>
      </div>
    </section>
  );
}
