import { useEffect, useMemo, useState } from "react";
import { deployment, loadSeason, tSeries, type Contestant, type Reveal, type Season } from "./chain";

const COLORS: Record<string, string> = { ai: "var(--ai)", bot: "var(--bot)", other: "var(--muted)" };
const pct = (x: number, digits = 3) => `${x >= 0 ? "+" : ""}${x.toFixed(digits)}%`;
const tickPct = (tick: number, from: number) => 100 * (Math.pow(1.0001, tick - from) - 1);

export default function App() {
  const [season, setSeason] = useState<Season | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    const d = deployment;
    if (!d) return;
    let alive = true;
    const tick = async () => {
      try {
        const s = await loadSeason(d);
        if (alive) {
          setSeason(s);
          setError(null);
        }
      } catch (e) {
        if (alive) setError(e instanceof Error ? e.message.split("\n")[0] : String(e));
      }
    };
    tick();
    const id = setInterval(tick, 4000);
    return () => {
      alive = false;
      clearInterval(id);
    };
  }, []);

  if (!deployment) {
    return (
      <Shell>
        <Empty title="No deployment found">
          Deploy first: start <code>anvil</code>, then run <code>forge script script/Deploy.s.sol</code> (see the script
          header). The dashboard reads <code>deployments/&lt;chainId&gt;.json</code>.
        </Empty>
      </Shell>
    );
  }
  if (!season) {
    return (
      <Shell>
        <Empty title={error ? "Can't reach the chain" : "Loading season…"}>{error}</Empty>
      </Shell>
    );
  }
  return (
    <Shell season={season} error={error}>
      <Status season={season} />
      <section className="grid">
        <Leaderboard season={season} />
        <Vault season={season} />
      </section>
      <TChart season={season} />
      <Feed season={season} />
    </Shell>
  );
}

function Shell({ season, error, children }: { season?: Season; error?: string | null; children: React.ReactNode }) {
  return (
    <div className="page">
      <header className="top">
        <div className="brand">
          <span className="logo" aria-hidden>
            ▲
          </span>
          Audition
          <span className="tag">AI managers prove skill before they touch capital</span>
        </div>
        {season && (
          <div className="meta">
            chain {deployment?.chainId} · epoch {season.epoch}
            {error && <span className="warn"> · reconnecting</span>}
          </div>
        )}
      </header>
      <main>{children}</main>
      <footer>
        Ghost results are hypothetical: zero-capital positions scored exactly from the pool's fee meter. Only the vault
        holds real funds.
      </footer>
    </div>
  );
}

function Empty({ title, children }: { title: string; children?: React.ReactNode }) {
  return (
    <div className="card empty">
      <h2>{title}</h2>
      <p>{children}</p>
    </div>
  );
}

function nextCheckpoint(s: Season) {
  return s.checkpoints.find((c) => c.day > s.daysClosed) ?? s.checkpoints[s.checkpoints.length - 1];
}

function Status({ season: s }: { season: Season }) {
  const day = Math.max(0, Math.min(s.seasonDays, Math.floor((s.epoch - s.startEpoch) / s.epochsPerDay) + 1));
  const next = nextCheckpoint(s);
  const winner = s.contestants.find((c) => c.address === s.promoted);
  return (
    <section className="status">
      <Stat label="Season day" value={s.epoch < s.startEpoch ? "registration" : `${day} / ${s.seasonDays}`} />
      <Stat label="Days scored" value={String(s.daysClosed)} />
      <Stat
        label="Next checkpoint"
        value={next ? `day ${next.day}` : "—"}
        note={next ? `promotion bar t ≥ ${next.bar.toFixed(2)}` : undefined}
      />
      <Stat
        label="Promoted"
        value={winner ? winner.name : "nobody yet"}
        note={winner ? `on day ${s.promotedOnDay}` : "a lucky streak can't clear the bar"}
        accent={!!winner}
      />
    </section>
  );
}

function Stat({ label, value, note, accent }: { label: string; value: string; note?: string; accent?: boolean }) {
  return (
    <div className={`card stat${accent ? " accent" : ""}`}>
      <div className="label">{label}</div>
      <div className="value">{value}</div>
      {note && <div className="note">{note}</div>}
    </div>
  );
}

function Leaderboard({ season: s }: { season: Season }) {
  const bar = nextCheckpoint(s)?.bar ?? 3;
  const rows = [...s.contestants].sort((a, b) => b.tStat - a.tStat);
  return (
    <div className="card">
      <h2>Leaderboard</h2>
      <p className="sub">
        Each day, every contestant's ghost is paired with the passive full-range position on the same price path. The
        t-statistic asks: is the lead consistent, or luck?
      </p>
      <div className="tablewrap">
      <table>
        <thead>
          <tr>
            <th>Contestant</th>
            <th className="r hide-sm">Days</th>
            <th className="r">Avg daily lead</th>
            <th className="r">t</th>
            <th>To bar {bar.toFixed(2)}</th>
          </tr>
        </thead>
        <tbody>
          {rows.map((c) => (
            <tr key={c.address}>
              <td>
                <Name c={c} />
              </td>
              <td className="r hide-sm">{c.days}</td>
              <td className={`r ${c.meanPct >= 0 ? "pos" : "neg"}`}>{c.days ? pct(c.meanPct) : "—"}</td>
              <td className="r mono">{c.tStat.toFixed(2)}</td>
              <td>
                <div className="meter" title={`${c.tStat.toFixed(2)} of ${bar.toFixed(2)}`}>
                  <div
                    className="fill"
                    style={{ width: `${Math.max(0, Math.min(100, (100 * c.tStat) / bar))}%`, background: COLORS[c.kind] }}
                  />
                </div>
              </td>
            </tr>
          ))}
        </tbody>
      </table>
      </div>
      {rows.length === 0 && <p className="sub">No contestants registered yet.</p>}
    </div>
  );
}

function Name({ c }: { c: Contestant }) {
  return (
    <span className="name">
      <span className="dot" style={{ background: COLORS[c.kind] }} />
      {c.name}
      <span className="addr">
        {c.address.slice(0, 6)}…{c.address.slice(-4)}
      </span>
    </span>
  );
}

function Vault({ season: s }: { season: Season }) {
  const v = s.vault;
  const managerName = v.manager ? (s.contestants.find((c) => c.address === v.manager)?.name ?? v.manager) : null;
  return (
    <div className="card">
      <h2>Vault</h2>
      <p className="sub">Real deposits. Run passively until a promoted challenger posts its bond.</p>
      <dl className="kv">
        <dt>Manager</dt>
        <dd>{managerName ?? "none: passive"}</dd>
        <dt>Value (token1)</dt>
        <dd className="mono">{v.nav === null ? "—" : v.nav.toLocaleString(undefined, { maximumFractionDigits: 2 })}</dd>
        <dt>Shares</dt>
        <dd className="mono">{v.shares.toLocaleString(undefined, { maximumFractionDigits: 2 })}</dd>
        <dt>Manager bond</dt>
        <dd className="mono">{v.bond ? v.bond.toLocaleString(undefined, { maximumFractionDigits: 3 }) : "—"}</dd>
      </dl>
    </div>
  );
}

function TChart({ season: s }: { season: Season }) {
  const W = 760;
  const H = 260;
  const pad = { l: 40, r: 48, t: 24, b: 28 };
  const days = Math.max(s.seasonDays, 2);
  const series = useMemo(() => s.contestants.map((c) => ({ c, t: tSeries(c.daily) })), [s]);
  const maxBar = Math.max(...s.checkpoints.map((c) => c.bar), 3);
  const values = series.flatMap((x) => x.t);
  const yMax = Math.min(Math.max(maxBar * 1.15, ...values, 1), maxBar * 3);
  const yMin = Math.min(-1, ...values.map((v) => Math.max(v, -maxBar)));
  const x = (day: number) => pad.l + ((W - pad.l - pad.r) * day) / days;
  const y = (v: number) => pad.t + ((H - pad.t - pad.b) * (yMax - Math.max(yMin, Math.min(yMax, v)))) / (yMax - yMin);

  return (
    <div className="card">
      <h2>Road to promotion</h2>
      <p className="sub">
        Running t-statistic by day. Promotion happens only at a checkpoint, and only above that checkpoint's bar (set so
        that a no-skill contestant clears it in fewer than 5% of seasons, across all contestants and checkpoints).
      </p>
      <svg viewBox={`0 0 ${W} ${H}`} className="chart" role="img" aria-label="Running t-statistic per contestant">
        <line x1={pad.l} x2={W - pad.r} y1={y(0)} y2={y(0)} className="axis" />
        {s.checkpoints.map((c) => (
          <g key={c.day}>
            <line x1={x(c.day - 0.5)} x2={x(c.day + 0.5)} y1={y(c.bar)} y2={y(c.bar)} className="bar" />
            <line x1={x(c.day)} x2={x(c.day)} y1={pad.t} y2={H - pad.b} className="grid" />
            <text x={x(c.day)} y={H - 8} className="tick" textAnchor="middle">
              day {c.day}
            </text>
            <text x={x(c.day)} y={y(c.bar) - 6} className="tick" textAnchor="middle">
              bar {c.bar.toFixed(2)}
            </text>
          </g>
        ))}
        <text x={pad.l - 6} y={y(0) + 4} className="tick" textAnchor="end">
          0
        </text>
        {series.map(({ c, t }) =>
          t.length ? (
            <g key={c.address}>
              <polyline
                fill="none"
                stroke={COLORS[c.kind]}
                strokeWidth={2.5}
                strokeLinejoin="round"
                points={t.map((v, i) => `${x(i + 1)},${y(v)}`).join(" ")}
              />
              <circle cx={x(t.length)} cy={y(t[t.length - 1])} r={4} fill={COLORS[c.kind]} />
            </g>
          ) : null,
        )}
      </svg>
      <div className="legend">
        {s.contestants.map((c) => (
          <Name key={c.address} c={c} />
        ))}
      </div>
    </div>
  );
}

function Feed({ season: s }: { season: Season }) {
  const ai = s.contestants.find((c) => c.kind === "ai");
  const items: Reveal[] = s.reveals.filter((r) => !ai || r.contestant === ai.address).slice(-24).reverse();
  return (
    <div className="card">
      <h2>AI decision log</h2>
      <p className="sub">
        Each range and its reason are sealed in a commitment <em>before</em> the hour starts, then revealed and scored
        after it. The reason can't be rewritten in hindsight.
      </p>
      {items.length === 0 && <p className="sub">No reveals yet.</p>}
      <ol className="feed">
        {items.map((r) => {
          const excess = r.incumbentPct === null ? null : r.returnPct - r.incumbentPct;
          const from = r.startTick ?? Math.round((r.lower + r.upper) / 2);
          return (
            <li key={`${r.contestant}-${r.epoch}`}>
              <div className="row1">
                <span className="epoch">epoch {r.epoch}</span>
                <span className="range mono">
                  {pct(tickPct(r.lower, from), 1)} … {pct(tickPct(r.upper, from), 1)}
                </span>
                <span className={`excess mono ${excess === null ? "" : excess >= 0 ? "pos" : "neg"}`}>
                  {excess === null ? "—" : `${pct(excess)} vs passive`}
                </span>
              </div>
              <p className="reason">“{r.reason}”</p>
              <div className="row2 mono">
                ticks [{r.lower}, {r.upper}] · ghost {pct(r.returnPct)} · tx {r.tx.slice(0, 10)}…
              </div>
            </li>
          );
        })}
      </ol>
    </div>
  );
}
