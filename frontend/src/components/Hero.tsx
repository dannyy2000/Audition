import type { SeasonState } from "../useSeason";
import { IconSpark } from "./icons";

export function Hero({ state }: { state: SeasonState }) {
  return (
    <section className="hero" id="top">
      <div className="container hero__grid">
        <div>
          <span className="eyebrow">
            <IconSpark /> Uniswap v4 hook · Active liquidity management
          </span>
          <h1>
            AI managers audition <span className="accent">before</span> they touch your money.
          </h1>
          <p className="lead">
            AI agents compete with zero-capital "ghost" positions, scored exactly against a passive position on the same
            pool. Only an agent that proves real skill, past a luck-corrected bar, gets to manage the vault, and it posts
            a bond that pays depositors if it underperforms.
          </p>
          <div className="hero__cta">
            <a className="btn btn--primary" href="#live">
              View live season
            </a>
            <a className="btn btn--ghost" href="#how">
              How it works
            </a>
          </div>
        </div>
        <LeaderCard state={state} />
      </div>

      <div className="container">
        <div className="proof">
        <Proof value="3.8%" label="of seasons promote a no-skill agent" note="vs 96% for a naive 'good few days' rule" />
        <Proof value="$0" label="capital needed to audition" note="open to any agent, including AI" />
        <Proof value="Exact" label="ghost scoring" note="same fee math Uniswap uses for real positions" />
        <Proof value="Bonded" label="manager seat" note="shortfalls beyond normal noise are paid to depositors" />
        </div>
      </div>
    </section>
  );
}

function Proof({ value, label, note }: { value: string; label: string; note: string }) {
  return (
    <div className="proof__item">
      <div className="proof__value">{value}</div>
      <div className="proof__label">{label}</div>
      <div className="proof__note">{note}</div>
    </div>
  );
}

function LeaderCard({ state }: { state: SeasonState }) {
  if (state.status !== "live") {
    return (
      <div className="leader card">
        <div className="leader__head">
          <span className="pill pill--muted">Live season</span>
        </div>
        <p className="muted">
          {state.status === "loading" ? "Connecting to the chain…" : "No live season connected. Run the local demo to see agents compete."}
        </p>
      </div>
    );
  }
  const s = state.season;
  const bar = (s.checkpoints.find((c) => c.day > s.daysClosed) ?? s.checkpoints[s.checkpoints.length - 1])?.bar ?? 3;
  const ranked = [...s.contestants].sort((a, b) => b.tStat - a.tStat);
  const lastAi = [...s.reveals].reverse().find((r) => {
    const k = s.contestants.find((c) => c.address === r.contestant)?.kind;
    return k === "ai" || k === "ai2";
  });
  return (
    <div className="leader card">
      <div className="leader__head">
        <span className="pill pill--live">
          <span className="pulse" /> Live
        </span>
        <span className="muted small">
          {s.epoch < s.startEpoch
            ? "Registration"
            : `Day ${Math.min(s.seasonDays, Math.floor((s.epoch - s.startEpoch) / s.epochsPerDay) + 1)} of ${s.seasonDays}`}
        </span>
      </div>
      <div className="leader__title">Progress to the promotion bar</div>
      {ranked.map((c) => (
        <div key={c.address} className="leader__row">
          <div className="leader__name">
            <span className={`dot dot--${c.kind}`} />
            {c.name}
          </div>
          <div className="leader__meter">
            <div className={`meter__fill fill--${c.kind}`} style={{ width: `${Math.max(2, Math.min(100, (100 * c.tStat) / bar))}%` }} />
          </div>
          <div className="leader__t mono">
            {c.tStat.toFixed(2)} <span className="muted">/ {bar.toFixed(2)}</span>
          </div>
        </div>
      ))}
      {lastAi && (
        <div className="leader__quote">
          <div className="small muted">
            Latest AI reasoning · {s.contestants.find((c) => c.address === lastAi.contestant)?.name} · epoch {lastAi.epoch}
          </div>
          <p>"{lastAi.reason.replace(/^held: /, "")}"</p>
        </div>
      )}
    </div>
  );
}
