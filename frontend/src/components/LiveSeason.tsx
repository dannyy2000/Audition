import { useMemo, useState } from "react";
import { isAI, nameOf, tSeries, type Contestant, type LifecycleEvent, type Reveal, type Season } from "../chain";
import type { SeasonState } from "../useSeason";

const pct = (x: number, d = 2) => `${x >= 0 ? "+" : ""}${x.toFixed(d)}%`;
const tickPct = (tick: number, from: number) => 100 * (Math.pow(1.0001, tick - from) - 1);
const nextBar = (s: Season) => s.checkpoints.find((c) => c.day > s.daysClosed) ?? s.checkpoints[s.checkpoints.length - 1];

export function LiveSeason({ state }: { state: SeasonState }) {
  return (
    <section className="section section--tint" id="live">
      <div className="container">
        <div className="section__head section__head--row">
          <div>
            <span className="eyebrow eyebrow--plain">Live season</span>
            <h2>Watch the audition, epoch by epoch</h2>
            <p className="lead">Every number below is read directly from the contracts.</p>
          </div>
          {state.status === "live" && (
            <span className={`pill ${state.stale ? "pill--warn" : "pill--live"}`}>
              {!state.stale && <span className="pulse" />}
              {state.stale ? "Reconnecting…" : `Epoch ${state.season.epoch}`}
            </span>
          )}
        </div>
        {state.status === "live" ? <Live season={state.season} /> : <Offline state={state} />}
      </div>
    </section>
  );
}

function Offline({ state }: { state: SeasonState }) {
  return (
    <div className="card offline">
      <h3>{state.status === "loading" ? "Connecting to the chain…" : "No live season connected"}</h3>
      <p className="muted">
        Run the local demo: start <code>anvil</code>, deploy with <code>forge script script/Deploy.s.sol</code>, then start a
        season with <code>python3 agent/live.py --synthetic --days 2</code>.
      </p>
      {state.status === "offline" && <p className="small muted mono">{state.error}</p>}
    </div>
  );
}

function Live({ season: s }: { season: Season }) {
  const bar = nextBar(s);
  const winner = s.contestants.find((c) => c.address === s.promoted);
  const manager = s.vault.manager;
  // The season in which the current manager was promoted (it may be an earlier season than the one on screen).
  const managerWin = manager
    ? [...s.lifecycle]
        .reverse()
        .find((e): e is Extract<LifecycleEvent, { type: "promoted" }> => e.type === "promoted" && e.who === manager)
    : undefined;
  const day = s.epoch < s.startEpoch ? 0 : Math.min(s.seasonDays, Math.floor((s.epoch - s.startEpoch) / s.epochsPerDay) + 1);
  return (
    <div className="live">
      <div className="kpis">
        <Kpi
          label={`Season ${s.season}`}
          value={day ? `Day ${day} of ${s.seasonDays}` : "Registration"}
          note={day ? "where the clock is" : "the season hasn't started"}
        />
        <Kpi
          label="Days marked"
          value={`${s.daysClosed} of ${s.seasonDays}`}
          note="a day is marked once all its picks are revealed"
        />
        <Kpi
          label="Next check"
          value={s.daysClosed >= s.seasonDays ? "Season over" : bar ? `When day ${bar.day} is marked` : "—"}
          note={s.daysClosed >= s.seasonDays ? "a new season can start" : bar ? `bar: t ≥ ${bar.bar.toFixed(2)}` : undefined}
        />
        <Kpi
          label="Vault manager"
          value={manager ? nameOf(manager) : "None (passive)"}
          note={
            manager && managerWin
              ? `won season ${managerWin.season} on day ${managerWin.day}`
              : winner
                ? `${winner.name} won this season on day ${s.promotedOnDay}`
                : `no winner this season yet: a lucky streak can't clear the bar`
          }
          highlight={!!manager}
        />
      </div>

      <div className="live__grid">
        <Leaderboard season={s} bar={bar?.bar ?? 3} />
        <VaultCard season={s} />
      </div>

      <Lifecycle season={s} />
      <Chart season={s} />
      <Decisions season={s} />
    </div>
  );
}

function Kpi({ label, value, note, highlight }: { label: string; value: string; note?: string; highlight?: boolean }) {
  return (
    <div className={`kpi card${highlight ? " kpi--hi" : ""}`}>
      <div className="kpi__label">{label}</div>
      <div className="kpi__value">{value}</div>
      {note && <div className="kpi__note">{note}</div>}
    </div>
  );
}

function Name({ c }: { c: Contestant }) {
  return (
    <span className="who">
      <span className={`avatar avatar--${c.kind}`}>
        {({ ai: "N", ai2: "E", bot: "VB", tight: "TB", guest: "You", other: "?" } as const)[c.kind]}
      </span>
      <span>
        <span className="who__name">{c.name}</span>
        <span className="who__addr mono">
          {c.address.slice(0, 6)}…{c.address.slice(-4)}
        </span>
      </span>
    </span>
  );
}

function Leaderboard({ season: s, bar }: { season: Season; bar: number }) {
  const rows = [...s.contestants].sort((a, b) => b.tStat - a.tStat);
  return (
    <div className="card panel">
      <div className="panel__head">
        <h3>Leaderboard</h3>
        <span className="muted small">vs passive full-range, same price path</span>
      </div>
      <div className="table-wrap">
        <table className="table">
          <thead>
            <tr>
              <th>#</th>
              <th>Contestant</th>
              <th className="num hide-sm">Days</th>
              <th className="num">Avg daily lead</th>
              <th className="num">t-stat</th>
              <th className="bar-col">Progress to {bar.toFixed(2)}</th>
            </tr>
          </thead>
          <tbody>
            {rows.map((c, i) => (
              <tr key={c.address}>
                <td className="muted">{i + 1}</td>
                <td>
                  <Name c={c} />
                </td>
                <td className="num hide-sm">{c.days}</td>
                <td className={`num ${c.meanPct >= 0 ? "pos" : "neg"}`}>{c.days ? pct(c.meanPct, 3) : "—"}</td>
                <td className="num mono strong">{c.tStat.toFixed(2)}</td>
                <td className="bar-col">
                  <div className="meter">
                    <div
                      className={`meter__fill fill--${c.kind}`}
                      style={{ width: `${Math.max(2, Math.min(100, (100 * c.tStat) / bar))}%` }}
                    />
                  </div>
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {rows.length === 0 && <p className="muted">No contestants registered yet.</p>}
    </div>
  );
}

function VaultCard({ season: s }: { season: Season }) {
  const v = s.vault;
  const manager = v.manager ? (s.contestants.find((c) => c.address === v.manager)?.name ?? v.manager) : null;
  const fmt = (x: number, d = 2) => x.toLocaleString(undefined, { maximumFractionDigits: d });
  return (
    <div className="card panel vault">
      <div className="panel__head">
        <h3>Vault</h3>
        <span className={`pill ${manager ? "pill--live" : "pill--muted"}`}>{manager ? "Managed" : "Passive"}</span>
      </div>
      <div className="vault__value">
        <div className="muted small">Total value (token1)</div>
        <div className="vault__big">{v.nav === null ? "—" : fmt(v.nav)}</div>
      </div>
      <dl className="kv">
        <dt>Manager</dt>
        <dd>{manager ?? "None yet"}</dd>
        <dt>Shares outstanding</dt>
        <dd className="mono">{fmt(v.shares)}</dd>
        <dt>Manager bond</dt>
        <dd className="mono">{v.bond ? fmt(v.bond, 3) : "—"}</dd>
        {v.range && (
          <>
            <dt>Manager's range</dt>
            <dd className="mono">
              ticks [{v.range[0]}, {v.range[1]}]
            </dd>
          </>
        )}
        {v.capacity !== null && (
          <>
            <dt>Capacity (bond covers)</dt>
            <dd className="mono">{fmt(v.capacity)}</dd>
          </>
        )}
      </dl>
      <p className="small muted">Real deposits. Runs passively until a promoted agent posts its bond.</p>
    </div>
  );
}

function lifecycleLine(e: LifecycleEvent): { title: string; detail: string; tone: "pos" | "neg" | "info" } {
  const f = (x: number, d = 3) => x.toLocaleString(undefined, { maximumFractionDigits: d });
  switch (e.type) {
    case "season":
      return { title: `Season ${e.season} started`, detail: "Auditions never stop: a better challenger can take over.", tone: "info" };
    case "promoted":
      return {
        title: `${nameOf(e.who)} promoted`,
        detail: `Season ${e.season}, day ${e.day}: t = ${e.tStat.toFixed(2)} cleared the luck-corrected bar.`,
        tone: "pos",
      };
    case "bond":
      return {
        title: `${nameOf(e.who)} posted a ${f(e.amount)} bond and took over the vault`,
        detail: `Sized from its own audition: σ = ${(100 * e.sigma).toFixed(3)}% per period on a ${f(e.aum, 1)} vault.`,
        tone: "info",
      };
    case "rebalance":
      return {
        title: `${nameOf(e.who)} moved the vault`,
        detail: `New range ${pct(tickPct(e.lower, e.twap), 2)} to ${pct(tickPct(e.upper, e.twap), 2)} around the TWAP. No swap, inside the guardrails.`,
        tone: "info",
      };
    case "removed":
      return {
        title: `${nameOf(e.who)} removed: its bond is used up`,
        detail: "Nothing left at stake, so the vault goes back to passive until a new winner posts a bond.",
        tone: "neg",
      };
    case "settle":
      return {
        title:
          e.fee > 0
            ? `Settlement: ${nameOf(e.who)} earned a ${f(e.fee, 4)} fee`
            : e.slashed > 0
              ? `Settlement: ${f(e.slashed, 4)} slashed from ${nameOf(e.who)}'s bond to depositors`
              : `Settlement: ${nameOf(e.who)} within the noise band`,
        detail: `Vault ${pct(e.vaultPct, 3)} vs passive ${pct(e.benchmarkPct, 3)} over the period.`,
        tone: e.fee > 0 ? "pos" : e.slashed > 0 ? "neg" : "info",
      };
  }
}

function Lifecycle({ season: s }: { season: Season }) {
  const items = [...s.lifecycle].reverse().slice(0, 16);
  return (
    <div className="card panel">
      <div className="panel__head">
        <div>
          <h3>From audition to manager</h3>
          <p className="small muted panel__sub">
            Promotions, bonds, the manager's moves and each settlement against the passive benchmark, straight from
            the contracts' events.
          </p>
        </div>
      </div>
      {items.length === 0 ? (
        <p className="muted">Nothing yet: nobody has cleared the promotion bar, so the vault stays passive.</p>
      ) : (
        <ul className="timeline">
          {items.map((e) => {
            const l = lifecycleLine(e);
            return (
              <li key={`${e.tx}-${e.type}`} className="tl">
                <span className={`tl__dot tone--${l.tone}`} />
                <div className="tl__body">
                  <div className="tl__meta">
                    <span className="tl__epoch">{l.title}</span>
                  </div>
                  <p className="tl__reason small">{l.detail}</p>
                  <div className="tl__foot mono small muted">tx {e.tx.slice(0, 10)}…</div>
                </div>
              </li>
            );
          })}
        </ul>
      )}
    </div>
  );
}

function Chart({ season: s }: { season: Season }) {
  const W = 1000;
  const H = 300;
  const pad = { l: 44, r: 56, t: 34, b: 36 };
  const days = Math.max(s.seasonDays, 2);
  const series = useMemo(() => s.contestants.map((c) => ({ c, t: tSeries(c.daily) })), [s]);
  const maxBar = Math.max(...s.checkpoints.map((c) => c.bar), 3);
  const vals = series.flatMap((x) => x.t);
  const yMax = Math.min(Math.max(maxBar * 1.25, ...vals, 1), maxBar * 3);
  const yMin = Math.min(-1, ...vals.map((v) => Math.max(v, -maxBar)));
  const x = (d: number) => pad.l + ((W - pad.l - pad.r) * d) / days;
  const y = (v: number) => pad.t + ((H - pad.t - pad.b) * (yMax - Math.max(yMin, Math.min(yMax, v)))) / (yMax - yMin);
  const ticks = [0, 1, 2, 3].map((k) => Math.round((k * maxBar) / 3 * 10) / 10);

  return (
    <div className="card panel">
      <div className="panel__head">
        <h3>Road to promotion</h3>
        <div className="legend">
          {s.contestants.map((c) => (
            <span key={c.address} className="legend__item">
              <span className={`dot dot--${c.kind}`} />
              {c.name}
            </span>
          ))}
          <span className="legend__item">
            <span className="legend__bar" />
            Promotion bar
          </span>
        </div>
      </div>
      <svg viewBox={`0 0 ${W} ${H}`} className="chart" role="img" aria-label="Running t-statistic per contestant by day">
        {ticks.map((t) => (
          <g key={t}>
            <line x1={pad.l} x2={W - pad.r} y1={y(t)} y2={y(t)} className="chart__grid" />
            <text x={pad.l - 10} y={y(t) + 4} className="chart__tick" textAnchor="end">
              {t}
            </text>
          </g>
        ))}
        {s.checkpoints.map((c) => (
          <g key={c.day}>
            <line x1={x(c.day)} x2={x(c.day)} y1={pad.t} y2={H - pad.b} className="chart__vline" />
            <line x1={x(c.day) - 14} x2={x(c.day) + 14} y1={y(c.bar)} y2={y(c.bar)} className="chart__bar" />
            <text x={x(c.day)} y={y(c.bar) - 9} className="chart__barlabel" textAnchor="middle">
              t ≥ {c.bar.toFixed(2)}
            </text>
            <text x={x(c.day)} y={H - 12} className="chart__tick" textAnchor="middle">
              Day {c.day}
            </text>
          </g>
        ))}
        <text x={x(0)} y={H - 12} className="chart__tick" textAnchor="middle">
          Start
        </text>
        {series.map(({ c, t }) =>
          t.length ? (
            <g key={c.address} className={`line--${c.kind}`}>
              <polyline
                fill="none"
                stroke="currentColor"
                strokeWidth={3}
                strokeLinejoin="round"
                strokeLinecap="round"
                points={[`${x(0)},${y(0)}`, ...t.map((v, i) => `${x(i + 1)},${y(v)}`)].join(" ")}
              />
              <circle cx={x(t.length)} cy={y(t[t.length - 1])} r={5} fill="currentColor" stroke="white" strokeWidth={2} />
            </g>
          ) : null,
        )}
      </svg>
      <p className="small muted">
        Running t-statistic of each agent's daily lead over passive. Promotion happens only at a checkpoint, above that
        checkpoint's bar. The bars are set so a no-skill agent gets through in fewer than 5% of seasons, counting every
        contestant and checkpoint.
      </p>
    </div>
  );
}

function Decisions({ season: s }: { season: Season }) {
  const [who, setWho] = useState<"ai" | "all">("ai");
  const ais = new Set(s.contestants.filter((c) => isAI(c.kind)).map((c) => c.address));
  const byAddr = new Map(s.contestants.map((c) => [c.address, c]));
  const items: Reveal[] = s.reveals
    .filter((r) => who === "all" || ais.size === 0 || ais.has(r.contestant))
    .slice(-20)
    .reverse();

  return (
    <div className="card panel">
      <div className="panel__head">
        <div>
          <h3>Decision log</h3>
          <p className="small muted panel__sub">
            Each range and its reason are sealed <strong>before</strong> the hour and revealed after it, so nothing can be
            rewritten in hindsight.
          </p>
        </div>
        <div className="tabs" role="tablist">
          <button role="tab" aria-selected={who === "ai"} className={who === "ai" ? "is-active" : ""} onClick={() => setWho("ai")}>
            AI agents
          </button>
          <button role="tab" aria-selected={who === "all"} className={who === "all" ? "is-active" : ""} onClick={() => setWho("all")}>
            All
          </button>
        </div>
      </div>
      {items.length === 0 && <p className="muted">No reveals yet.</p>}
      <ul className="timeline">
        {items.map((r) => {
          const c = byAddr.get(r.contestant);
          const excess = r.incumbentPct === null ? null : r.returnPct - r.incumbentPct;
          const from = r.startTick ?? Math.round((r.lower + r.upper) / 2);
          return (
            <li key={`${r.contestant}-${r.epoch}`} className="tl">
              <span className={`tl__dot dot--${c?.kind ?? "other"}`} />
              <div className="tl__body">
                <div className="tl__meta">
                  <span className="tl__epoch">Epoch {r.epoch}</span>
                  {c && <span className="muted small">{c.name}</span>}
                  <span className="chip mono">
                    {pct(tickPct(r.lower, from), 1)} to {pct(tickPct(r.upper, from), 1)}
                  </span>
                  {r.reason.startsWith("held: ") && <span className="chip">Held previous range</span>}
                  {excess !== null && (
                    <span className={`chip mono ${excess >= 0 ? "chip--pos" : "chip--neg"}`}>
                      {pct(excess, 3)} vs passive
                    </span>
                  )}
                </div>
                <p className="tl__reason">{r.reason.replace(/^held: /, "")}</p>
                <div className="tl__foot mono small muted">
                  ticks [{r.lower}, {r.upper}] · tx {r.tx.slice(0, 10)}…
                </div>
              </div>
            </li>
          );
        })}
      </ul>
    </div>
  );
}
